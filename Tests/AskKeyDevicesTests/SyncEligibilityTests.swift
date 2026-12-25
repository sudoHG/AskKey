@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// Eligibility, final Leave heads, final exclusions and exposure (credential-sync spec →
/// Admissions, epochs and eligibility).
final class SyncEligibilityTests: XCTestCase {
    private typealias T = SyncTestData

    private func verdicts(_ eligibility: SyncEligibility, _ versions: [SyncItemVersion],
                          wrapEpoch: UInt32 = 1) -> [SyncEligibility.Verdict] {
        versions.map { eligibility.verdict(for: $0, wrapEpoch: wrapEpoch) }
    }

    func testACurrentAdmissionsVersionsAreEligibleWithinItsRange() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        try await macs.append(.rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep), by: "A", to: ["A", "B"])
        try await macs.append(macs.add("C"), by: "A")
        // An Add on a branch the Mac does not follow resolves nothing.
        let elsewhere = try await macs.append(macs.add("D"), by: "B", after: addB)
        let eligibility = SyncEligibility(state: try macs.chain(following: macs.statements[3].digest).state)
        let eligible = SyncEligibility.Verdict.eligible(.current)
        XCTAssertEqual(eligibility.verdict(for: try macs.version(by: "B"), wrapEpoch: 1), eligible)
        XCTAssertEqual(eligibility.verdict(for: try macs.version(by: "B"), wrapEpoch: 2), eligible)
        XCTAssertEqual(eligibility.verdict(for: try macs.version(by: "B", firstEpoch: 2), wrapEpoch: 2), eligible)
        XCTAssertEqual(eligibility.verdict(for: try macs.version(by: "C", firstEpoch: 2), wrapEpoch: 2), eligible)

        var forged = try macs.version(by: "B").bytes
        forged[forged.count - HybridSignature.byteCount] ^= 1
        let refused: [(SyncItemVersion, UInt32, SyncEligibility.Refusal)] = [
            (try macs.version(by: "B", firstEpoch: 3), 3, .epochOutsideRange),
            (try macs.version(by: "B", firstEpoch: 2), 1, .epochOutsideRange),
            // C was admitted under epoch 2, so its range starts there.
            (try macs.version(by: "C", firstEpoch: 1), 2, .epochOutsideRange),
            (try macs.version(by: "B", admission: T.digest("stranger")), 1, .unknownWriter),
            (try macs.version(by: "D", admission: elsewhere.digest), 1, .unknownWriter),
            (try macs.version(by: "B", admission: macs.admission("A")), 1, .wrongWriter),
            (try SyncItemVersion(bytes: forged), 1, .badSignature),
            (try macs.version(by: "B", library: T.id("other library")), 1, .wrongLibrary),
        ]
        for (index, (version, wrap, refusal)) in refused.enumerated() {
            XCTAssertEqual(eligibility.verdict(for: version, wrapEpoch: wrap), .setAside(refusal), "case \(index)")
        }
    }

    func testARemovedAdmissionsVersionsCountOnlyIfItsRemoveListsThem() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let oldB = try macs.admission("B")
        let (listed, unlisted) = (try macs.version(by: "B", item: "x"), try macs.version(by: "B", item: "y"))
        let elsewhere = SyncStatement.DepartedVersion(writerAdmission: oldB, itemID: T.id("z"), versionDigest: unlisted.digest)
        let remove = try await macs.append(.remove(target: oldB, exposure: .lostOrOutOfControl, newEpoch: 2,
                                                   departed: [macs.departed("B", version: listed), elsewhere], recoveryKey: .keep),
                                           by: "A", to: ["A"])
        let rejoin = try await macs.append(macs.add("B", headID: T.id("head B 2")), by: "A")
        let chain = try macs.chain()
        // Before the Remove both were current.
        let before = SyncEligibility(state: try XCTUnwrap(chain.state(after: addB.digest)))
        XCTAssertEqual(verdicts(before, [listed, unlisted]), [.eligible(.current), .eligible(.current)])
        // After it, only the exact listed version counts; an entry under another item does not.
        let after = SyncEligibility(state: try XCTUnwrap(chain.state(after: remove.digest)))
        XCTAssertEqual(verdicts(after, [listed, unlisted]), [.eligible(.listed), .held])
        // A Mac added again does not revive its old admission's versions.
        let rejoined = SyncEligibility(state: chain.state)
        let newer = try macs.version(by: "B", item: "y", counter: 2, firstEpoch: 2)
        XCTAssertEqual(chain.tip, rejoin)
        XCTAssertEqual(newer.writerAdmission, rejoin.digest)
        XCTAssertEqual(verdicts(rejoined, [listed, unlisted], wrapEpoch: 2), [.eligible(.listed), .held])
        XCTAssertEqual(verdicts(rejoined, [newer], wrapEpoch: 2), [.eligible(.current)])
        // Its new range starts at the epoch it was added under.
        XCTAssertEqual(verdicts(rejoined, [try macs.version(by: "B", item: "y", counter: 2)], wrapEpoch: 2),
                       [.setAside(.epochOutsideRange)])
        // Exclusions are final, also for a writer that is current on the chain given now.
        let excluding = SyncEligibility(state: chain.state, departureExclusions: [listed.digest, newer.digest])
        XCTAssertEqual(verdicts(excluding, [listed]), [.held])
        XCTAssertEqual(verdicts(excluding, [newer], wrapEpoch: 2), [.held])
    }

    /// What a choice at a fork leaves out of the chain is withdrawn, unless its writer is a member still. A version held
    /// before stays held there, but only while a pair that can be verified verifies.
    func testWhatAChoiceLeavesOutIsWithdrawnAndStaysHeld() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A"), addC = try await macs.append(macs.add("C"), by: "A")
        let left = try await macs.append(macs.add("D"), by: "B", after: addC)
        let remove = try await macs.append(.remove(target: addB.digest, exposure: .lostOrOutOfControl, newEpoch: 2, departed: [],
                                                   recoveryKey: .keep), by: "A", after: addC, to: ["A", "C"])
        let state = try macs.chain(chosen: [remove.digest], following: remove.digest).state
        let eligibility = SyncEligibility(state: state)
        let unknown = try macs.version(by: "D", admission: left.digest), later = try macs.version(by: "B", firstEpoch: 2)
        let member = try macs.version(by: "C", firstEpoch: 3), stranger = try macs.version(by: "C", library: T.id("other library"))
        var forged = later.bytes
        forged[forged.count - HybridSignature.byteCount] ^= 1
        let unverified = try SyncItemVersion(bytes: forged)
        XCTAssertEqual(unverified.digest, later.digest)
        let all = [unknown, later, member, stranger, unverified]
        XCTAssertEqual(verdicts(eligibility, all, wrapEpoch: 3), [
            .setAside(.unknownWriter), .setAside(.epochOutsideRange), .setAside(.epochOutsideRange), .setAside(.wrongLibrary),
            .setAside(.badSignature)
        ])
        XCTAssertEqual(all.map { eligibility.withdraws($0, wrapEpoch: 3) }, [true, true, false, false, false])
        XCTAssertEqual(try [macs.version(by: "B"), macs.version(by: "C")].map { eligibility.withdraws($0, wrapEpoch: 1) }, [true, false])
        let excluding = eligibility.excluding(all.map(\.digest))
        XCTAssertEqual(verdicts(excluding, all, wrapEpoch: 3), [.held, .held, .held, .setAside(.wrongLibrary), .setAside(.badSignature)])
        XCTAssertEqual(all.map { excluding.withdraws($0, wrapEpoch: 3) }, [true, true, true, false, false])
    }

    func testALeaversFinalHeadDecidesUntilItsRotate() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        try await macs.append(macs.add("C"), by: "A")
        let (named, unnamed, other) = (try macs.version(by: "B", item: "named"), try macs.version(by: "B", item: "unnamed"),
                                       try macs.version(by: "B", item: "other"))
        let head = try macs.head(by: "B", counter: 5, listing: [named])
        let leave = try await macs.append(.leave(.leaveSync, finalHead: .init(counter: 5, digest: head.digest)), by: "B")
        let rotate = try await macs.append(.rotate(leaves: [leave.digest], newEpoch: 2, departed: [macs.departed("B", version: unnamed)],
                                                   recoveryKey: .keep), by: "A", to: ["A", "C"])
        let chain = try macs.chain()
        let pending = try XCTUnwrap(chain.state(after: leave.digest))
        let withHead = SyncEligibility(state: pending, finalHeads: [head])
        XCTAssertTrue(withHead.isFinalHead(head))
        XCTAssertEqual(verdicts(withHead, [named, unnamed]), [.eligible(.finalHead), .staged])
        XCTAssertEqual(verdicts(SyncEligibility(state: pending), [named, unnamed]), [.staged, .staged])

        // The Rotate decides: listed, named by the final head, or held.
        XCTAssertEqual(chain.tip, rotate)
        XCTAssertEqual(verdicts(SyncEligibility(state: chain.state, finalHeads: [head]), [named, unnamed, other]),
                       [.eligible(.finalHead), .eligible(.listed), .held])
        // A Mac that cannot open the final head, such as one that joined after its epoch retired,
        // holds what no Rotate lists.
        XCTAssertEqual(verdicts(SyncEligibility(state: chain.state), [named, unnamed]), [.held, .eligible(.listed)])
        // A version held at the Rotate stays held once the head arrives.
        XCTAssertEqual(verdicts(SyncEligibility(state: chain.state, finalHeads: [head], departureExclusions: [named.digest]), [named]), [.held])

        // Only the exact head the Leave names counts: another digest, counter or head ID, or a
        // pair that does not verify under the leaver's card.
        var forgedBytes = head.bytes
        forgedBytes[forgedBytes.count - HybridSignature.byteCount] ^= 1
        let impostors = [
            try macs.head(by: "B", counter: 5, listing: [named, other]),
            try macs.head(by: "B", counter: 6, listing: [named]),
            try macs.head(by: "B", counter: 5, listing: [named], headID: T.id("head C")),
            try macs.head(by: "C", counter: 5, listing: [named]),
            try SyncHead(bytes: forgedBytes),
        ]
        XCTAssertEqual(try SyncHead(bytes: forgedBytes).digest, head.digest)
        for (index, impostor) in impostors.enumerated() {
            let eligibility = SyncEligibility(state: pending, finalHeads: [impostor])
            XCTAssertFalse(eligibility.isFinalHead(impostor), "impostor \(index)")
            XCTAssertEqual(verdicts(eligibility, [named, other]), [.staged, .staged], "impostor \(index)")
        }
    }

    func testEachLeaveOfARunIsJudgedByItsOwnHead() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        try await macs.append(macs.add("C"), by: "A")
        let (fromB, fromC) = (try macs.version(by: "B", item: "b"), try macs.version(by: "C", item: "c"))
        let headB = try macs.head(by: "B", listing: [fromB, fromC])
        let headC = try macs.head(by: "C", listing: [])
        let leaveB = try await macs.append(.leave(.leaveSync, finalHead: .init(counter: 5, digest: headB.digest)), by: "B")
        let leaveC = try await macs.append(.leave(.localErase, finalHead: .init(counter: 5, digest: headC.digest)), by: "C")
        let pending = SyncEligibility(state: try macs.chain().state, finalHeads: [headB, headC])
        XCTAssertEqual(pending.state.pendingLeaves, [leaveB.digest, leaveC.digest].sorted())
        XCTAssertEqual(verdicts(pending, [fromB, fromC]), [.eligible(.finalHead), .staged])
        try await macs.append(.rotate(leaves: [leaveB.digest, leaveC.digest].sorted(), newEpoch: 2, departed: [], recoveryKey: .keep),
                              by: "A", to: ["A"])
        let rotated = SyncEligibility(state: try macs.chain().state, finalHeads: [headB, headC])
        XCTAssertEqual(verdicts(rotated, [fromB, fromC]), [.eligible(.finalHead), .held])
    }

    func testTheLastMembersLeaveKeepsWhatItsHeadNames() async throws {
        let macs = SyncTestMacs()
        let key = try macs.recoveryKey()
        try await macs.found("A")
        try await macs.append(.recovery(.set(key.publicKeys)), by: "A")
        let (named, unnamed) = (try macs.version(by: "A", item: "named"), try macs.version(by: "A", item: "unnamed"))
        let head = try macs.head(by: "A", listing: [named])
        try await macs.append(.leave(.leaveSync, finalHead: .init(counter: 5, digest: head.digest)), by: "A")
        let state = try macs.chain().state
        XCTAssertEqual(state.members, [])
        XCTAssertEqual(state.recoveryKey?.publicKeys, key.publicKeys)
        // No member is left to append a Rotate, so what the head does not name is held.
        XCTAssertEqual(verdicts(SyncEligibility(state: state, finalHeads: [head]), [named, unnamed]), [.eligible(.finalHead), .held])
    }

    func testALeaveWithoutAFinalHeadNamesNone() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        let version = try macs.version(by: "B")
        let head = try macs.head(by: "B", listing: [version])
        try await macs.append(.leave(.joinCancelled, finalHead: nil), by: "B")
        let eligibility = SyncEligibility(state: try macs.chain().state, finalHeads: [head])
        XCTAssertFalse(eligibility.isFinalHead(head))
        XCTAssertEqual(verdicts(eligibility, [version]), [.staged])
    }

    func testExposureCoversWhatADepartedMacCouldRead() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        try await macs.append(macs.add("C"), by: "A")
        let (b, c) = (try macs.admission("B"), try macs.admission("C"))
        let remove = try await macs.append(.remove(target: b, exposure: .lostOrOutOfControl, newEpoch: 2, departed: [],
                                                   recoveryKey: .keep), by: "A", to: ["A", "C"])
        let leave = try await macs.append(.leave(.leaveSync, finalHead: nil), by: "C")
        try await macs.append(.rotate(leaves: [leave.digest], newEpoch: 3, departed: [], recoveryKey: .keep), by: "A", to: ["A"])
        let exposures = try macs.chain().state.exposures
        XCTAssertEqual(exposures, [.init(admission: b, lastEpoch: 1, answer: .lostOrOutOfControl, statement: remove.digest),
                                   .init(admission: c, lastEpoch: 2, answer: nil, statement: leave.digest)])
        let (removed, left) = (exposures[0], exposures[1])
        let (first, second, third) = (try macs.version(by: "A", firstEpoch: 1), try macs.version(by: "A", firstEpoch: 2),
                                      try macs.version(by: "A", firstEpoch: 3))
        XCTAssertEqual([first, second, third].map(removed.covers), [true, false, false])
        XCTAssertEqual([first, second, third].map(removed.isReplacement), [false, true, true])
        XCTAssertEqual([first, second, third].map(left.covers), [true, true, false])
        XCTAssertEqual([first, second, third].map(left.isReplacement), [false, false, true])
        XCTAssertTrue(removed.covers(try macs.version(by: "B", admission: b)))
    }
}
