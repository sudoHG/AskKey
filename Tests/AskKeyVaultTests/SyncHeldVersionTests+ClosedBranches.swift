import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c item 1, from the verification of fix round 5 (R6): a remote resolution that closes this Mac's branch while
/// the version carrying it is built and unconfirmed keeps the branch's content, a resolution naming the branch's
/// applied digest closes it past a newer version built here, and a closed branch keeps its original. Synthetic
/// values only.
extension SyncHeldVersionTests {
    /// R6 Fable R1-1 = Astra R1-1: an unsent Hide over this Mac's branch, built and not confirmed, then the
    /// resolution and its cleanup in one fetch. The pending Hide takes the branch's content before the built version
    /// retires, so this Mac's side keeps its edit and meets the resolution as an automatic resolution.
    func testAnUnsentHideOverAnUnconfirmedBranchKeepsTheBranchsEditThroughItsResolution() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-UNCONFIRMED")
        let branch = try XCTUnwrap(try build(library, macs).first { $0.kind == .branch }, "built, not confirmed")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                         value: "synthetic-local")
        XCTAssertEqual(try receive(library, macs, resolution, cleanup), [.conflict, .closedBranch])
        XCTAssertEqual(try object(try intent(library, credential: id).revision).components.first?.value,
                       .text("synthetic-local"), "the branch's content")
        let resolved = try XCTUnwrap(try build(library, macs).first { $0.itemID == remote.version.itemID })
        XCTAssertEqual(resolved.kind, .credential, "no branch of the original's content")
        XCTAssertEqual(try object(resolved.content).components.first?.value, .text("synthetic-local"))
        XCTAssertEqual(try object(resolved.content).permission, .hidden, "the stricter")
        try assertFresh(resolved, over: [resolution.version.vector, branch.vector], macs)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
    }

    /// R6 Fable R1-2: a Hide built on this Mac's confirmed branch and not confirmed itself, then a resolution naming
    /// the branch's applied digest. The resolver decided on what CloudKit held, so the branch closes at once, the
    /// Hide's version retires, and the resolution applies, with Hidden published over it.
    func testAResolutionNamingTheAppliedDigestClosesABranchPastANewerUnconfirmedVersion() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-NEWER-BUILT")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try build(library, macs).first, "the Hide on the branch, unconfirmed")
        XCTAssertEqual(hidden.itemID, branch.itemID)
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                         value: "synthetic-resolved")
        XCTAssertEqual(try receive(library, macs, resolution), [.conflict])
        XCTAssertEqual(try record(library, branch.itemID)?.payload.closed, true, "closed by the resolution")
        XCTAssertEqual(try library.vault.syncSendsDue().filter { try $0.version().itemID == branch.itemID }.count, 0)
        XCTAssertEqual(try value(library, id), "synthetic-resolved", "this Mac's branch gave way")
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.row(id), .hidden)
        let republished = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(republished.itemID, remote.version.itemID)
        XCTAssertEqual(try object(republished.content).permission, .hidden)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
    }

    /// R6 Astra R2-1: a branch closed while its only version is built here and unconfirmed keeps its original, so a
    /// later cleanup naming another original is still set aside, and the record is still the original's.
    func testAClosedBranchWhoseOnlyVersionRetiredKeepsItsOriginal() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-ORIGIN-KEPT")
        let branch = try XCTUnwrap(try build(library, macs).first { $0.kind == .branch })
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let (resolution, _) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                   value: "synthetic-local")
        XCTAssertEqual(try receive(library, macs, resolution), [.conflict])
        XCTAssertNil(try record(library, branch.itemID)?.payload.applied)
        XCTAssertEqual(try library.store.readSyncTables { try $0.branchRecords(origin: remote.version.itemID) }
            .map(\.itemID), [branch.itemID])
        let elsewhere = try macs.item("A", branch.itemID, ["A": 9, "Here": 9], kind: .branch,
                                      origin: Macs.id("another original"),
                                      resolves: [other.version.digest, branch.digest], content: nil)
        XCTAssertEqual(try receive(library, macs, elsewhere), [.setAside])
    }

    /// R6 Fable R1-3 = Astra R1-2: the delayed confirmation of this Mac's branch, released by Keep while its
    /// republish is queued, leaves the conflict not ready across a reopen, until the republished version is confirmed.
    func testADelayedConfirmationOfAReleasedBranchKeepsItsRepublishAcrossARestart() async throws {
        let (library, macs, item, original) = try await releasedBranch("SYNTHETIC-DELAYED", confirmed: false)
        try confirm(library, [original])
        XCTAssertEqual(try record(library, original.itemID)?.payload.republishing, true)
        XCTAssertFalse(try conflict(library).isReady, "the republish is still queued")
        try restart(library)
        XCTAssertFalse(try conflict(library).isReady)
        let built = try build(library, macs)
        XCTAssertEqual(Set(built.map(\.itemID)), [item, original.itemID])
        let republished = try XCTUnwrap(built.first { $0.itemID == original.itemID })
        XCTAssertEqual(republished.vector.compare(original.vector), .dominates, "on the branch's own vector")
        XCTAssertFalse(try conflict(library).isReady, "built, not yet confirmed")
        try confirm(library, built)
        XCTAssertTrue(try conflict(library).isReady)
        XCTAssertNil(try record(library, original.itemID)?.payload.republishing)
    }

    /// R6 Astra R2-2: a remote resolution naming the republished version, built and unconfirmed over the branch's
    /// applied version, closes the branch and retires that version.
    func testAResolutionNamingTheBuiltReplacementOverAnAppliedBranchRetiresIt() async throws {
        let (library, macs, item, original) = try await releasedBranch("SYNTHETIC-REPLACEMENT", confirmed: true)
        let built = try build(library, macs)
        let replacement = try XCTUnwrap(built.first { $0.itemID == original.itemID })
        try confirm(library, built.filter { $0.itemID == item })
        let kept = try XCTUnwrap(try record(library, item)?.payload.applied).version()
        let resolution = try macs.item("A", item, ["A": 9, "B": 2, "Here": replacement.vector.counter(for: try here(macs))],
                                       resolves: [kept.digest, replacement.digest],
                                       content: Macs.credential("SYNTHETIC-REPLACEMENT", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, resolution), [.applied])
        XCTAssertEqual(try record(library, original.itemID)?.payload.closed, true)
        XCTAssertEqual(try library.vault.syncSendsDue().filter { try $0.version().itemID == original.itemID }.count, 0)
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).reasons.filter { $0.kind == .conflict }, [])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try value(library, id), "synthetic-a")
    }

    // MARK: Helpers

    /// This Mac's branch for its edit, built (and confirmed when `confirmed`); B is removed, and Keep releases the
    /// branch and queues its republish.
    private func releasedBranch(_ name: String, confirmed: Bool) async throws
        -> (SyncPermissionLibrary, Macs, SyncID, SyncItemVersion) {
        let (library, macs) = try await makeMember()
        let item = Macs.id(name)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(name))),
                       [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: name, value: "synthetic-here"), using: .allow)
        let side = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, side), [.conflict])
        let branch = try XCTUnwrap(try build(library, macs).first { $0.kind == .branch })
        if confirmed { try confirm(library, [branch]) }
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .keep)
        XCTAssertFalse(try conflict(library).isReady, "until the republished version is confirmed")
        return (library, macs, item, branch)
    }
}
