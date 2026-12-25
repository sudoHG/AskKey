import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What a merge makes of the changes that stand beside the library's credentials, decided or not (credential-sync spec →
/// Joining and the merge plan → Plan rules and Commit). Synthetic values only.
final class SyncMergeDecisionTests: SyncMergeTestCase {
    private typealias Shown = SyncShownCredential
    private let earliest = Date(timeIntervalSince1970: 3_800_000_000)
    private let early = Date(timeIntervalSince1970: 3_900_000_000), late = Date(timeIntervalSince1970: 4_000_000_000)

    /// A cleanup sets the row to the limits that are left, and the earlier expiry of this Mac is one of them although it is
    /// not published yet. A change that still waits for a decision limits both Macs further.
    func testACleanupKeepsTheEarlierExpiryOfALinkedPair() async throws {
        let (library, macs) = try await makeJoining()
        let names = ["SYNTHETIC-LATER-THERE", "SYNTHETIC-NONE-THERE", "SYNTHETIC-OPEN"]
        for name in names { try local(library, name, "synthetic-same", expiresAt: early) }
        let items = try [
            remote(macs, names[0], "synthetic-same", expiresAt: late), cleanup(macs, "cleanup 1", of: Macs.id(names[0]), ["A": 1]),
            remote(macs, names[1], "synthetic-same"), cleanup(macs, "cleanup 2", of: Macs.id(names[1]), ["A": 2]),
            remote(macs, names[2], "synthetic-same", expiresAt: late), cleanup(macs, "cleanup 3", of: Macs.id(names[2]), ["A": 3]),
            branch(macs, "open", of: Macs.id(names[2]), ["A": 4],
                   Macs.credential(names[2], value: "synthetic-a", expiresAt: earliest)),
        ]
        let other = try otherMac(library, macs, items)
        let plan = try merge(library, macs, items)
        XCTAssertEqual(plan.differing, names.map { .init(name: $0, settings: [.expiry(early)]) })
        XCTAssertEqual(plan.openConflicts, 1)
        let expected: [String: Shown] = [
            names[0]: .used("synthetic-same", expiresAt: early), names[1]: .used("synthetic-same", expiresAt: early),
            names[2]: .used("synthetic-same", expiresAt: earliest),
        ]
        XCTAssertEqual(try shown(library), expected)
        let sent = try deliver(library, macs, to: other).filter { $0.kind == .credential }
        XCTAssertTrue(try sent.allSatisfy { try object($0.content).expiresAt == early }, "nothing of the open change is published")
        XCTAssertTrue(Set(try sent.map { try object($0.content).name }).isSuperset(of: names.dropLast()))
        XCTAssertEqual(try shown(library), expected)
        XCTAssertEqual(try shown(other), expected)
        XCTAssertEqual(try other.vault.syncConflicts().count, 1)
    }

    /// While the conflict with a deletion is open, the credential is in the Recycle Bin. The plan says so.
    func testAnUndecidedDeletionIsInThePlan() async throws {
        let (library, macs) = try await makeJoining()
        let deleted = "SYNTHETIC-DELETED", recycled = "SYNTHETIC-RECYCLED", bin = "SYNTHETIC-BIN", covered = "SYNTHETIC-COVERED"
        for name in [deleted, recycled, bin, covered] { try local(library, name, "synthetic-same", recycled: name == bin) }
        let originals = try [deleted, recycled, bin, covered].map { try remote(macs, $0, "synthetic-same", counters: ["A": 1, "B": 2]) }
        let branches: [SyncInboundItem] = try [
            branch(macs, "deletion", of: Macs.id(deleted), ["A": 2, "B": 1], nil),
            branch(macs, "recycling", of: Macs.id(recycled), ["A": 3, "B": 1], Macs.credential(
                recycled, value: "synthetic-same", deletedAt: Date(timeIntervalSince1970: 1_800_000_200))),
            branch(macs, "deletion of the one in the bin", of: Macs.id(bin), ["A": 4, "B": 1], nil),
            branch(macs, "covered deletion", of: Macs.id(covered), ["A": 1, "B": 1], nil),
        ]
        let items = originals + branches, other = try otherMac(library, macs, items)
        let plan = try merge(library, macs, items)
        XCTAssertEqual(plan.recycledHere, [deleted, recycled])
        XCTAssertEqual(plan.restoredHere, [])
        XCTAssertEqual([plan.same, plan.openConflicts], [4, 3])
        let expected: [String: Shown] = [deleted: .recycled(), recycled: .recycled(), bin: .recycled(), covered: .used("synthetic-same")]
        XCTAssertEqual(try shown(library), expected)
        XCTAssertEqual(try send(library, macs), [], "nobody decided it here")
        XCTAssertEqual(try shown(other), expected)
    }

    /// This Mac wrote the branch in its earlier membership. Its conflict opens here all the same, and what the link publishes
    /// is what the person chose, not what the conflict caps.
    func testALinkWithAnOpenConflictPublishesThePersonsPermission() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "Here"])
        let (original, id) = try remoteCredential(library, macs, "SYNTHETIC-OWN-BRANCH", permission: .allowed)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-OWN-BRANCH", value: "synthetic-value",
                                                                 permission: .ask), using: .allow)
        let branch = try macs.item("Here", Macs.id("own branch"), ["Here": 7, "B": 1], kind: .branch, origin: original.version.itemID,
                                   content: Macs.credential("SYNTHETIC-OWN-BRANCH", value: "synthetic-earlier", permission: .hidden))
        try await rejoin(library, macs, listing: [branch.version])
        try merge(library, macs, [original, branch])
        XCTAssertEqual(try conflict(library).source, branch.version.itemID.rawValue)
        XCTAssertEqual(try shown(library)["SYNTHETIC-OWN-BRANCH"]?.permission, .hidden, "the conflict's cap")
        let intent = try intent(library, credential: id)
        XCTAssertEqual(intent.permission, .ask, "the person's choice")
        XCTAssertNil(intent.revision)
    }

    /// B resolved a conflict without the Hide that this Mac had published over it: the version applied, and the Hide stands.
    func testAHideThatIsNotFulfilledIsTheChoiceHere() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-HIDE")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-local")
        try receive(library, macs, resolution, cleanup)
        XCTAssertEqual(try library.state(id).base, .ask)
        XCTAssertTrue(try library.state(id).hasHideIntent)

        try await rejoin(library, macs, listing: [branch])
        let plan = try merge(library, macs, [resolution, cleanup])
        XCTAssertEqual(plan.differing, [.init(name: "SYNTHETIC-HIDE", settings: [.permission(here: .hidden, library: .ask)])])
        XCTAssertEqual(try intent(library, credential: id).permission, .hidden)
        XCTAssertEqual(try shown(library), ["SYNTHETIC-HIDE": .used("synthetic-local", .hidden)])
    }
}
