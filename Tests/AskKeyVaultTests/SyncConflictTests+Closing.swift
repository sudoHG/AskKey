import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Closing branches on arrival, a collision's reason on a row created later, and one group identity on a member
/// (the items #455, #457 and #459 handed over). Synthetic values only.
extension SyncConflictTests {
    /// Astra R1-4: a resolution that meets a newer edit of the original as a conflict still closes the branch it
    /// names.
    func testAResolutionMeetingANewerOriginalEditStillClosesItsBranch() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("origin"), branchID = Macs.id("branch")
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-RACE", permission: .allowed))
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-RACE", value: "synthetic-c", permission: .hidden))
        XCTAssertEqual(try apply(library, macs, original, branch), [.applied, .conflict])
        let id = try credentialID(library, item)
        let newer = try macs.item("A", item, ["A": 1, "B": 1], content: Macs.credential(
            "SYNTHETIC-RACE", value: "synthetic-newer", permission: .allowed))
        XCTAssertEqual(try apply(library, macs, newer), [.applied])
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: branchID.rawValue, cap: .hidden)])

        let resolution = try macs.item("B", item, ["B": 2, "C": 1], resolves: [original.version.digest, branch.version.digest],
                                       content: Macs.credential("SYNTHETIC-RACE", value: "synthetic-resolved", permission: .ask))
        XCTAssertEqual(try apply(library, macs, resolution), [.conflict])
        XCTAssertEqual(try record(library, branchID)?.payload.closed, true)
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: resolution.version.digest.rawValue, cap: .ask)],
                       "only the resolution's own conflict stays")
        XCTAssertEqual(try apply(library, macs, branch), [.ignored])
    }

    /// Fable R1-6: a later version of a branch, or a cleanup, naming another origin is set aside.
    func testABranchVersionOrCleanupNamingAnotherOriginIsSetAside() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("origin"), other = Macs.id("other origin"), branchID = Macs.id("branch")
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-ORIGIN"))
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ORIGIN", value: "synthetic-c"))
        try apply(library, macs, original, try macs.item("B", other, ["B": 1], content: Macs.credential("SYNTHETIC-OTHER")),
                  branch)
        let moved = try macs.item("C", branchID, ["C": 2], kind: .branch, origin: other,
                                  content: Macs.credential("SYNTHETIC-OTHER", value: "synthetic-moved"))
        let cleanup = try macs.item("B", branchID, ["B": 2, "C": 1], kind: .branch, origin: other,
                                    resolves: [original.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try apply(library, macs, moved, cleanup), [.setAside, .setAside])
        XCTAssertNotEqual(try record(library, branchID)?.payload.closed, true)
        XCTAssertEqual(try library.state(try credentialID(library, item)).reasons.count, 1)
        XCTAssertEqual(try library.state(try credentialID(library, other)).reasons, [])
    }

    /// Astra R1-3: a cleanup that closes the last decision fulfils a Hide intent whose Hidden version is current.
    func testACleanupClosingTheLastDecisionFulfilsTheHideIntent() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-HIDDEN-CLEANUP")
        let branchID = Macs.id("branch")
        let branch = try macs.item("A", branchID, ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                   content: Macs.credential("SYNTHETIC-HIDDEN-CLEANUP", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try send(library, macs).first, "on the original, this Mac's side")
        XCTAssertEqual(restriction.itemID, remote.version.itemID)
        XCTAssertTrue(try library.state(id).hasHideIntent, "not while the branch is open")

        let cleanup = try macs.item("B", branchID, ["A": 1, "B": 2], kind: .branch, origin: remote.version.itemID,
                                    resolves: [restriction.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .hidden, synced: .hidden), "fulfilled")
    }

    /// Fable R2-1: a credential created while a concurrent collision of its item is open takes that collision's
    /// reason, and the retry, which finds the name taken by that credential's own item, converges as a conflict
    /// the person resolves.
    func testACredentialCreatedWhileItsItemsCollisionIsOpenTakesItsReasonAndTheRetryConverges() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-TAKEN", .ask)
        let item = Macs.id("arriving")
        let held = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-TAKEN", value: "synthetic-a",
                                                                                permission: .hidden))
        XCTAssertEqual(try receive(library, macs, held), [.collision])
        let concurrent = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-FREE", value: "synthetic-b",
                                                                                      permission: .allowed))
        XCTAssertEqual(try receive(library, macs, concurrent), [.applied])
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).reasons, [.collision(source: held.version.digest.rawValue, cap: .hidden)])
        XCTAssertEqual(try library.row(id), .hidden)

        XCTAssertEqual(try library.vault.retrySyncCollisions(context: macs.context(here: "Here")), [.conflict])
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: held.version.digest.rawValue, cap: .hidden)])
        let shown = try conflict(library)
        XCTAssertTrue(shown.isReady, "both sides are signed")
        try resolve(library, shown, .keepThisMacs)
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(Set(resolution.resolves), [held.version.digest, concurrent.version.digest])
        XCTAssertEqual(try object(resolution.content).name, "SYNTHETIC-FREE")
        XCTAssertEqual(try library.vault.syncCollisions(), [])
    }

    /// Astra R1-6: a member deletes a group in every spelling that normalizes alike and ungroups every credential
    /// in any of them; a Mac in no library still matches exactly.
    func testAMemberDeletesAGroupInEverySpellingThatNormalizesAlike() async throws {
        let (member, _) = try await makeMember()
        let solo = try makeLibrary()
        for library in [member, solo] {
            try library.vault.createCredentialGroup("Synthetic-Ops", using: .allow)
            _ = try library.vault.createTextCredential(.init(name: "SYNTHETIC-GROUPED", value: "synthetic-value",
                                                             groupName: "SYNTHETIC-OPS"), using: .allow)
            try library.vault.deleteCredentialGroup("synthetic-ops", using: .allow)
        }
        XCTAssertEqual(try member.vault.listCredentialGroups(), [])
        XCTAssertNil(try member.vault.listTextCredentials().first?.groupName)
        XCTAssertEqual(try solo.vault.listCredentialGroups(), ["SYNTHETIC-OPS", "Synthetic-Ops"], "unchanged")
    }
}
