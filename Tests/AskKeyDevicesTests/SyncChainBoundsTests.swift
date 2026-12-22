@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// What the chain validator checks, and what it leaves alone, when the server or a departed Mac
/// chooses the statements (credential-sync spec → Membership statements → The chain rule).
final class SyncChainBoundsTests: XCTestCase {
    private func rotation(_ epoch: UInt32) -> SyncStatement.Body {
        .rotate(leaves: [], newEpoch: epoch, departed: [], recoveryKey: .keep)
    }

    private func removal(_ target: SyncDigest, _ epoch: UInt32) -> SyncStatement.Body {
        .remove(target: target, exposure: .replacedOrReset, newEpoch: epoch, departed: [], recoveryKey: .keep)
    }

    func testNothingIsCheckedBelowAChildThePathDoesNotTake() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let removeB = try await macs.append(removal(macs.admission("B"), 2), by: "A", to: ["A"])
        // B, now removed, goes on from the position where it was a member. Its second statement
        // does not even verify, which nothing here finds out.
        let first = try await macs.append(rotation(2), by: "B", after: addB, to: ["A", "B"])
        var last = try await macs.append(rotation(3), by: "B", to: ["A", "B"], identity: "A")
        var below: Set = [last.digest]
        for epoch in 4...20 {
            last = try await macs.append(rotation(UInt32(epoch)), by: "B", to: ["A", "B"])
            below.insert(last.digest)
        }
        let choices: [(Set<SyncDigest>, SyncChain.Branch)] = [([], .competing), ([removeB.digest], .rejected)]
        for (chosen, branch) in choices {
            let chain = try macs.chain(chosen: chosen, following: removeB.digest)
            XCTAssertEqual(chain.path, [macs.found, addB, removeB])
            XCTAssertEqual(chain.unexamined, below)
            XCTAssertEqual(chain.refusals, [:])
            XCTAssertEqual(chain.admitted.count, 4)
            XCTAssertEqual(chain.admitted[first.digest], first)
            XCTAssertEqual(chain.branch(of: last.digest), branch)
            XCTAssertNil(chain.state(after: last.digest))
        }
        // Followed instead, it is checked.
        XCTAssertEqual(try macs.chain(following: first.digest).refusals[macs.statements[4].digest], .badSignature)
    }

    func testAChainNeedsTheStatementsItsMacFollowedAndChose() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let refused = try await macs.append(rotation(3), by: "A", after: addB, to: ["A", "B"])
        let removeB = try await macs.append(removal(macs.admission("B"), 2), by: "A", after: addB, to: ["A"])
        let withheld = macs.statements.filter { $0 != addB }
        let cases: [(statements: [SyncStatement], anchor: SyncStatement)] = [(withheld, removeB), (macs.statements, refused)]
        for (statements, anchor) in cases {
            let anchors: [(Set<SyncDigest>, SyncStatement)] = [([], anchor), ([anchor.digest], macs.found)]
            for (chosen, following) in anchors {
                XCTAssertThrowsError(try macs.chain(statements, chosen: chosen, following: following.digest)) {
                    XCTAssertEqual($0 as? SyncChainViolation, .unknownStatement)
                }
            }
        }
    }

    func testAnAdmittedStatementIsVerifiedOnce() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        var tampered = addB.bytes
        tampered[addB.signedBytes.count] ^= 1
        let copy = try SyncStatement(bytes: tampered)
        let next = try await macs.append(macs.add("C"), by: "B")
        // The copy kept from before stands for the digest, and later ones do not replace it.
        let chain = try SyncChain(statements: [macs.found, copy, next], verified: [addB], found: macs.found.digest, following: addB.digest)
        XCTAssertEqual(chain.path.map(\.bytes), [macs.found, addB, next].map(\.bytes))
        // Only its signatures are taken as checked.
        let late = try await macs.append(rotation(5), by: "A", to: ["A", "B", "C"])
        let refusing = try SyncChain(statements: macs.statements, verified: [late], found: macs.found.digest, following: next.digest)
        XCTAssertEqual(refusing.refusals, [late.digest: .wrongEpoch])
    }
}
