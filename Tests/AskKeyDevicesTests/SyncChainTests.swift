@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// The chain rule over signed statements (credential-sync spec → Membership statements).
final class SyncChainTests: XCTestCase {
    private typealias T = SyncTestData

    private func rotation(_ epoch: UInt32, leaves: [SyncStatement] = [], departed: [SyncStatement.DepartedVersion] = [],
                          key: SyncStatement.RecoveryKeyChange = .keep) -> SyncStatement.Body {
        .rotate(leaves: leaves.map(\.digest).sorted(), newEpoch: epoch, departed: departed, recoveryKey: key)
    }

    private func removal(_ target: SyncDigest, _ epoch: UInt32, departed: [SyncStatement.DepartedVersion] = [],
                         exposure: SyncStatement.Exposure = .replacedOrReset,
                         key: SyncStatement.RecoveryKeyChange = .keep) -> SyncStatement.Body {
        .remove(target: target, exposure: exposure, newEpoch: epoch, departed: departed, recoveryKey: key)
    }

    private func assertRefusals(_ chain: SyncChain, _ expected: [(SyncStatement, SyncChainViolation)],
                                file: StaticString = #filePath, line: UInt = #line) {
        for (index, (statement, violation)) in expected.enumerated() {
            XCTAssertEqual(chain.refusals[statement.digest], violation, "refusal \(index)", file: file, line: line)
            XCTAssertNil(chain.state(after: statement.digest), "refusal \(index)", file: file, line: line)
        }
    }

    func testTheIndependentVectorChainIsValid() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        struct File: Decodable {
            struct Signed: Decodable { let bytes: Data; let digest: String }
            let statements: [String: Signed]
            let head: Signed
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "sync", withExtension: "json"))
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        let statements = try ["found", "add", "recovery", "remove", "rotate", "leave"].map {
            try SyncStatement(bytes: XCTUnwrap(file.statements[$0]).bytes)
        }
        let (found, add, recovery, remove, rotate, leave) = (statements[0], statements[1], statements[2], statements[3],
                                                             statements[4], statements[5])
        let chain = try SyncChain(statements: statements.reversed(), found: found.digest, following: found.digest)
        XCTAssertEqual(chain.path, statements)
        XCTAssertEqual(chain.statement(at: 3), remove)
        XCTAssertNil(chain.statement(at: 6))
        XCTAssertEqual(chain.forks, [])
        XCTAssertEqual(chain.refusals, [:])
        XCTAssertEqual(chain.unlinked, [])
        let state = chain.state
        XCTAssertEqual(state.position, 5)
        XCTAssertEqual(state.newestEpoch, 3)
        XCTAssertEqual(state.members, [])
        XCTAssertEqual(state.pendingLeaves, [leave.digest])
        // The last member left with no Rotate after it, so the key it set stays set (amendment A3).
        XCTAssertEqual(state.recoveryKey, .init(publicKeys: try T.recoveryKey().publicKeys, setter: found.digest,
                                                statement: recovery.digest))
        let head = try XCTUnwrap(SyncDigest(rawValue: T.bytes(hex: file.head.digest)))
        let founder = try XCTUnwrap(state.admission(found.digest))
        XCTAssertEqual(founder.departure, .init(statement: leave.digest, cause: .left(.leaveSync, finalHead: .init(counter: 5, digest: head)),
                                                lastEpoch: 3, rotate: nil))
        let joiner = try XCTUnwrap(state.admission(add.digest))
        XCTAssertEqual(joiner.addedBy, found.digest)
        XCTAssertEqual(joiner.departure, .init(statement: remove.digest, cause: .removed(by: found.digest, exposure: .replacedOrReset),
                                               lastEpoch: 1, rotate: nil))
        XCTAssertEqual(state.admissions.map(\.digest), [found.digest, add.digest])
        XCTAssertEqual(state.epochRange(of: found.digest), 1...3)
        XCTAssertEqual(state.epochRange(of: add.digest), 1...1)
        XCTAssertEqual(state.listedVersions(of: add.digest), Set(remove.body.departed))
        XCTAssertEqual(state.listedVersions(of: add.digest).count, 2)
        XCTAssertEqual(chain.state(after: rotate.digest)?.members.map(\.digest), [found.digest])
    }

    func testTheChainStartsFromItsOwnFound() async throws {
        let macs = SyncTestMacs()
        let found = try await macs.found("A")
        var chain = try macs.chain()
        XCTAssertEqual(chain.path, [found])
        XCTAssertEqual(chain.state.members.map(\.digest), [found.digest])
        XCTAssertEqual(chain.state.admission(found.digest)?.addedBy, nil)
        XCTAssertEqual(chain.state.epochRange(of: found.digest), 1...1)
        XCTAssertEqual(chain.state.newestEpoch, 1)
        XCTAssertNil(chain.state.recoveryKey)

        // A second Found, and what follows it, is unlinked and never a fork.
        let other = SyncTestMacs()
        let otherFound = try await other.found("B")
        let otherAdd = try await other.append(other.add("C"), by: "B")
        chain = try macs.chain(macs.statements + other.statements)
        XCTAssertEqual(chain.path, [found])
        XCTAssertEqual(chain.forks, [])
        XCTAssertEqual(chain.unlinked, [otherFound.digest, otherAdd.digest])
        XCTAssertEqual(try other.chain(macs.statements + other.statements).path, [otherFound, otherAdd])
        for (statements, digest) in [(macs.statements, otherFound.digest), (other.statements, otherAdd.digest)] {
            XCTAssertThrowsError(try SyncChain(statements: statements, found: digest, following: digest)) {
                XCTAssertEqual($0 as? SyncChainViolation, .foundInvalid)
            }
        }

        // A Found counts only under the card it carries; a copy with a valid pair stands for the digest.
        var bytes = found.bytes
        bytes[found.signedBytes.count + HybridSignature.byteCount] ^= 1
        let forged = try SyncStatement(bytes: bytes)
        XCTAssertEqual(forged.digest, found.digest)
        XCTAssertThrowsError(try macs.chain([forged])) {
            XCTAssertEqual($0 as? SyncChainViolation, .foundInvalid)
        }
        XCTAssertEqual(try macs.chain([forged, found]).path.map(\.bytes), [found.bytes])
    }

    func testAddsAdmitUpToEightMembers() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        for name in ["B", "C", "D", "E", "F", "G", "H"] { try await macs.append(macs.add(name), by: "A") }
        let full = try XCTUnwrap(macs.statements.last)
        let ninth = try await macs.append(macs.add("I"), by: "B", after: full)
        var chain = try macs.chain()
        XCTAssertEqual(chain.state.members.count, 8)
        XCTAssertEqual(chain.tip, full)
        XCTAssertEqual(chain.state.admission(try macs.admission("C"))?.addedBy, try macs.admission("A"))
        assertRefusals(chain, [(ninth, .memberLimit)])

        // A Remove frees a place; the refused sibling never made a fork.
        let others = ["A", "B", "C", "D", "E", "F", "G"]
        let remove = try await macs.append(removal(macs.admission("H"), 2), by: "A", after: full, to: others)
        let added = try await macs.append(macs.add("J"), by: "B", after: remove)
        chain = try macs.chain()
        XCTAssertEqual(chain.tip, added)
        XCTAssertEqual(chain.forks, [])
        XCTAssertEqual(chain.state.members.count, 8)
        XCTAssertEqual(chain.state.admission(added.digest)?.firstEpoch, 2)
    }

    func testAnAddNeedsANewDeviceAndAnUnusedHeadID() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let oldB = try macs.admission("B")
        let again = try await macs.append(macs.add("B", headID: T.id("fresh")), by: "A", after: addB)
        let founderHead = try await macs.append(macs.add("C", headID: T.id("head A")), by: "A", after: addB)
        let removeB = try await macs.append(removal(oldB, 2), by: "A", after: addB, to: ["A"])
        // A removed Mac returns only through a new Add, and its old head ID stays taken.
        let oldHead = try await macs.append(macs.add("B"), by: "A", after: removeB)
        let rejoin = try await macs.append(macs.add("B", headID: T.id("head B 2")), by: "A", after: removeB)
        let chain = try macs.chain()
        assertRefusals(chain, [(again, .deviceAlreadyMember), (founderHead, .headIDReused), (oldHead, .headIDReused)])
        XCTAssertEqual(chain.path, [macs.found, addB, removeB, rejoin])
        XCTAssertEqual(chain.state.admission(oldB)?.isCurrent, false)
        XCTAssertEqual(chain.state.members.map(\.digest), [macs.found.digest, rejoin.digest].sorted())
        XCTAssertEqual(chain.state.admission(rejoin.digest)?.card, try macs.card("B"))
        XCTAssertEqual(chain.state.epochRange(of: rejoin.digest), 2...2)
    }

    func testEachStatementMustLinkAndVerify() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let forged = try await macs.append(rotation(2), by: "B", after: addB, to: ["A", "B"], identity: "A")
        let skipping = try await macs.append(rotation(2), by: "A", after: addB, to: ["A", "B"], position: 3)
        let elsewhere = try await macs.append(rotation(2), by: "A", after: addB, to: ["A", "B"], library: T.id("other library"))
        let child = try await macs.append(rotation(3), by: "A", after: forged, to: ["A", "B"])
        let grandchild = try await macs.append(rotation(4), by: "A", after: child, to: ["A", "B"])
        var tampered = addB.bytes
        tampered[addB.signedBytes.count] ^= 1
        let badCopy = try SyncStatement(bytes: tampered)
        let chain = try macs.chain()
        assertRefusals(chain, [(forged, .badSignature), (skipping, .wrongPosition), (elsewhere, .wrongLibrary),
                               (child, .invalidPredecessor), (grandchild, .invalidPredecessor)])
        XCTAssertEqual(chain.path, [macs.found, addB])
        XCTAssertEqual(try macs.chain([macs.found, badCopy]).refusals[addB.digest], .badSignature)
        XCTAssertEqual(try macs.chain([badCopy, macs.found, addB]).path.map(\.bytes), [macs.found.bytes, addB.bytes])
    }

    func testADepartedSignerAppendsNothingInAnyDeliveryOrder() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        let addC = try await macs.append(macs.add("C"), by: "A")
        let remove = try await macs.append(removal(macs.admission("B"), 2), by: "A", to: ["A", "C"])
        let late = try await macs.append(rotation(3), by: "B", after: remove, to: ["A", "C"])
        let lateChild = try await macs.append(rotation(4), by: "A", after: late, to: ["A", "C"])
        // At an older position, where it was still a member, it makes a fork instead.
        let old = try await macs.append(removal(macs.admission("A"), 2), by: "B", after: addC, to: ["B", "C"])
        let all = macs.statements
        var generator = SystemRandomNumberGenerator()
        for order in [all, all.reversed(), all.shuffled(using: &generator), all.shuffled(using: &generator)] {
            var chain = try macs.chain(order)
            XCTAssertEqual(chain.forks, [.init(predecessor: addC.digest, children: [remove.digest, old.digest].sorted(),
                                               followed: nil, isChosen: false)])
            XCTAssertEqual(chain.path.last, addC)
            XCTAssertTrue(chain.hasOpenFork)
            chain = try macs.chain(order, following: remove.digest)
            assertRefusals(chain, [(late, .signerNotMember), (lateChild, .invalidPredecessor)])
            XCTAssertEqual(chain.path.last, remove)
            XCTAssertTrue(chain.hasOpenFork)
        }
        // Before the Remove arrives the late statements wait unlinked; then they are refused.
        let early = try macs.chain(all.filter { $0 != remove && $0 != old })
        XCTAssertEqual(early.unlinked, [late.digest, lateChild.digest])
        XCTAssertEqual(early.refusals, [:])
        XCTAssertEqual(early.tip, addC)
    }

    func testARemoveEndsACurrentMemberOtherThanItsSigner() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        let base = try await macs.append(macs.add("C"), by: "A")
        let b = try macs.admission("B")
        let stranger = try await macs.append(removal(T.digest("stranger"), 2), by: "A", after: base, to: ["A", "B", "C"])
        let othersEntries = try await macs.append(removal(b, 2, departed: [macs.departed("C")]), by: "A", after: base, to: ["A", "C"])
        let skipping = try await macs.append(removal(b, 3), by: "A", after: base, to: ["A", "C"])
        let missing = try await macs.append(removal(b, 2), by: "A", after: base, to: ["A"])
        let extra = try await macs.append(removal(b, 2), by: "A", after: base,
                                          envelopes: [macs.admission("A"), macs.admission("C"), T.digest("stranger")])
        let entry = try macs.departed("B", item: "x")
        let remove = try await macs.append(removal(b, 2, departed: [entry], exposure: .lostOrOutOfControl), by: "A", after: base,
                                           to: ["A", "C"])
        // Removal racing removal, serialized by the tip: the second's signer was the first's target.
        let raced = try await macs.append(removal(macs.admission("A"), 3), by: "B", after: remove, to: ["B", "C"])
        let twice = try await macs.append(removal(b, 3), by: "C", after: remove, to: ["A", "C"])
        let chain = try macs.chain()
        assertRefusals(chain, [(stranger, .targetNotMember), (othersEntries, .departedWriter), (skipping, .wrongEpoch),
                               (missing, .wrongEnvelopes), (extra, .wrongEnvelopes), (raced, .signerNotMember),
                               (twice, .targetNotMember)])
        XCTAssertEqual(chain.tip, remove)
        XCTAssertEqual(chain.forks, [])
        let state = chain.state
        XCTAssertEqual(state.members.map(\.digest), [macs.found.digest, try macs.admission("C")].sorted())
        XCTAssertEqual(state.newestEpoch, 2)
        XCTAssertEqual(state.admission(b)?.departure,
                       .init(statement: remove.digest, cause: .removed(by: macs.found.digest, exposure: .lostOrOutOfControl),
                             lastEpoch: 1, rotate: nil))
        XCTAssertEqual(state.listedVersions(of: b), [entry])
        XCTAssertEqual(state.epochRange(of: b), 1...1)
        XCTAssertEqual(state.epochRange(of: macs.found.digest), 1...2)
    }

    func testPendingLeavesAdmitOnlyLeavesAndTheRotateThatListsThem() async throws {
        let macs = SyncTestMacs()
        let key = try macs.recoveryKey()
        try await macs.found("A")
        for name in ["B", "C", "D"] { try await macs.append(macs.add(name), by: "A") }
        let leaveB = try await macs.append(.leave(.leaveSync, finalHead: nil), by: "B")
        let add = try await macs.append(macs.add("E"), by: "A", after: leaveB)
        let remove = try await macs.append(removal(macs.admission("C"), 2), by: "A", after: leaveB, to: ["A", "D"])
        let recovery = try await macs.append(.recovery(.set(key.publicKeys)), by: "A", after: leaveB)
        let empty = try await macs.append(rotation(2), by: "A", after: leaveB, to: ["A", "C", "D"])
        let byLeaver = try await macs.append(rotation(2, leaves: [leaveB]), by: "B", after: leaveB, to: ["A", "C", "D"])
        let leaveC = try await macs.append(.leave(.localErase, finalHead: nil), by: "C", after: leaveB)
        let partial = try await macs.append(rotation(2, leaves: [leaveB]), by: "A", after: leaveC, to: ["A", "D"])
        let othersEntries = try await macs.append(rotation(2, leaves: [leaveB, leaveC], departed: [macs.departed("A")]), by: "A",
                                                  after: leaveC, to: ["A", "D"])
        let entries = try [macs.departed("B", item: "b"), macs.departed("C", item: "c")]
        let rotate = try await macs.append(rotation(2, leaves: [leaveB, leaveC], departed: entries), by: "D", after: leaveC,
                                           to: ["A", "D"])
        let stale = try await macs.append(rotation(3, leaves: [leaveB]), by: "A", after: rotate, to: ["A", "D"])
        let next = try await macs.append(rotation(3), by: "A", after: rotate, to: ["A", "D"])
        let chain = try macs.chain()
        assertRefusals(chain, [(add, .leavePending), (remove, .leavePending), (recovery, .leavePending),
                               (empty, .leavesNotPending), (byLeaver, .signerNotMember), (partial, .leavesNotPending),
                               (othersEntries, .departedWriter), (stale, .leavesNotPending)])
        XCTAssertEqual(chain.path.suffix(4), [leaveB, leaveC, rotate, next])
        XCTAssertEqual(chain.forks, [])
        let pending = try XCTUnwrap(chain.state(after: leaveC.digest))
        XCTAssertEqual(pending.pendingLeaves, [leaveB.digest, leaveC.digest].sorted())
        XCTAssertEqual(pending.members.map(\.digest), try [macs.admission("A"), macs.admission("D")].sorted())
        XCTAssertEqual(pending.newestEpoch, 1)
        let state = chain.state
        XCTAssertEqual(state.pendingLeaves, [])
        XCTAssertEqual(state.newestEpoch, 3)
        let b = try macs.admission("B")
        XCTAssertEqual(state.admission(b)?.departure, .init(statement: leaveB.digest, cause: .left(.leaveSync, finalHead: nil),
                                                             lastEpoch: 1, rotate: rotate.digest))
        XCTAssertEqual(state.admission(try macs.admission("C"))?.departure?.rotate, rotate.digest)
        XCTAssertEqual(state.listedVersions(of: b), [entries[0]])
        XCTAssertEqual(state.listedVersions(of: try macs.admission("C")), [entries[1]])
    }

    func testRecoveryActionsFollowTheKeyState() async throws {
        let macs = SyncTestMacs()
        let (first, second) = (try macs.recoveryKey(0), try macs.recoveryKey(1))
        try await macs.found("A")
        let base = try await macs.append(macs.add("B"), by: "A")
        let b = try macs.admission("B")
        // With no key set: only Recovery action 1 changes it, and nothing issues a recovery envelope.
        let replaceNone = try await macs.append(.recovery(.replace(first.publicKeys, newEpoch: 2)), by: "A", after: base, to: ["A", "B"])
        let removeNone = try await macs.append(.recovery(.remove(newEpoch: 2)), by: "A", after: base, to: ["A", "B"])
        let clearingRemove = try await macs.append(removal(b, 2, key: .clear), by: "A", after: base, to: ["A"])
        let replacingRemove = try await macs.append(removal(b, 2, key: .replace(first.publicKeys)), by: "A", after: base, to: ["A"])
        let clearingRotate = try await macs.append(rotation(2, key: .clear), by: "A", after: base, to: ["A", "B"])
        let strayEnvelope = try await macs.append(rotation(2), by: "A", after: base, to: ["A", "B"], recoveryEnvelope: true)
        let set = try await macs.append(.recovery(.set(first.publicKeys)), by: "A", after: base)
        // With a key set: no second action 1, and every rotation issues a recovery envelope.
        let setAgain = try await macs.append(.recovery(.set(second.publicKeys)), by: "B", after: set)
        let noEnvelope = try await macs.append(rotation(2), by: "A", after: set, to: ["A", "B"])
        let removeNoEnvelope = try await macs.append(removal(b, 2), by: "A", after: set, to: ["A"])
        let replace = try await macs.append(.recovery(.replace(second.publicKeys, newEpoch: 2)), by: "B", after: set, to: ["A", "B"])
        let removed = try await macs.append(.recovery(.remove(newEpoch: 3)), by: "A", after: replace, to: ["A", "B"])
        let setAfterRemoval = try await macs.append(.recovery(.set(first.publicKeys)), by: "B", after: removed)
        let chain = try macs.chain()
        assertRefusals(chain, [(replaceNone, .recoveryKeyState), (removeNone, .recoveryKeyState),
                               (clearingRemove, .recoveryKeyState), (replacingRemove, .recoveryKeyState),
                               (clearingRotate, .recoveryKeyState), (strayEnvelope, .recoveryEnvelope),
                               (setAgain, .recoveryKeyState), (noEnvelope, .recoveryEnvelope),
                               (removeNoEnvelope, .recoveryEnvelope)])
        XCTAssertEqual(chain.path.suffix(4), [set, replace, removed, setAfterRemoval])
        XCTAssertEqual(chain.state(after: set.digest)?.recoveryKey,
                       .init(publicKeys: first.publicKeys, setter: macs.found.digest, statement: set.digest))
        XCTAssertEqual(chain.state(after: replace.digest)?.recoveryKey,
                       .init(publicKeys: second.publicKeys, setter: b, statement: replace.digest))
        XCTAssertEqual(chain.state(after: replace.digest)?.newestEpoch, 2)
        XCTAssertNil(chain.state(after: removed.digest)?.recoveryKey)
        XCTAssertEqual(chain.state.recoveryKey?.setter, b)
    }

    func testTheKeysSetterClearsItWhenItDeparts() async throws {
        let macs = SyncTestMacs()
        let (first, second) = (try macs.recoveryKey(0), try macs.recoveryKey(1))
        try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        try await macs.append(macs.add("C"), by: "A")
        let set = try await macs.append(.recovery(.set(first.publicKeys)), by: "B")
        let (b, c) = (try macs.admission("B"), try macs.admission("C"))
        // The setter's Remove clears the key.
        let keeps = try await macs.append(removal(b, 2), by: "A", after: set, to: ["A", "C"], recoveryEnvelope: true)
        let replaces = try await macs.append(removal(b, 2, key: .replace(second.publicKeys)), by: "A", after: set, to: ["A", "C"])
        let clears = try await macs.append(removal(b, 2, key: .clear), by: "A", after: set, to: ["A", "C"])
        // Any other Remove may keep, clear or replace it; a replacement makes the remover its setter.
        let keepsOther = try await macs.append(removal(c, 2), by: "A", after: set, to: ["A", "B"], recoveryEnvelope: true)
        let clearsOther = try await macs.append(removal(c, 2, key: .clear), by: "B", after: set, to: ["A", "B"])
        let replacesOther = try await macs.append(removal(c, 2, key: .replace(second.publicKeys)), by: "A", after: set,
                                                  to: ["A", "B"])
        // The Rotate that lists the setter's Leave clears it; every other Rotate keeps it.
        let leaveB = try await macs.append(.leave(.identityReset, finalHead: nil), by: "B", after: set)
        let keepsAfterSetter = try await macs.append(rotation(2, leaves: [leaveB]), by: "A", after: leaveB, to: ["A", "C"],
                                                     recoveryEnvelope: true)
        let clearsAfterSetter = try await macs.append(rotation(2, leaves: [leaveB], key: .clear), by: "A", after: leaveB, to: ["A", "C"])
        let leaveC = try await macs.append(.leave(.leaveSync, finalHead: nil), by: "C", after: set)
        let clearsAfterOther = try await macs.append(rotation(2, leaves: [leaveC], key: .clear), by: "A", after: leaveC, to: ["A", "B"])
        let keepsAfterOther = try await macs.append(rotation(2, leaves: [leaveC]), by: "A", after: leaveC, to: ["A", "B"],
                                                    recoveryEnvelope: true)
        let clearsEmpty = try await macs.append(rotation(2, key: .clear), by: "A", after: set, to: ["A", "B", "C"])
        let chain = try macs.chain()
        assertRefusals(chain, [(keeps, .recoveryKeySetter), (replaces, .recoveryKeySetter), (clearsEmpty, .recoveryKeySetter)])
        assertRefusals(try macs.chain(following: leaveB.digest), [(keepsAfterSetter, .recoveryKeySetter)])
        assertRefusals(try macs.chain(following: leaveC.digest), [(clearsAfterOther, .recoveryKeySetter)])
        let kept = SyncRecoveryKeyState(publicKeys: first.publicKeys, setter: b, statement: set.digest)
        let replaced = SyncRecoveryKeyState(publicKeys: second.publicKeys, setter: macs.found.digest, statement: replacesOther.digest)
        let expected: [(SyncStatement, SyncRecoveryKeyState?)] = [
            (clears, nil), (keepsOther, kept), (clearsOther, nil), (replacesOther, replaced), (clearsAfterSetter, nil),
            (keepsAfterOther, kept),
        ]
        for (statement, key) in expected {
            XCTAssertEqual(try XCTUnwrap(chain.state(after: statement.digest)).recoveryKey, key)
        }
        // Valid siblings of one statement are forks; refused ones are not.
        XCTAssertEqual(chain.forks.map(\.predecessor), [set.digest])
        XCTAssertEqual(chain.forks.first?.children.count, 6)
    }

    func testEpochsRiseByOneAndBoundEachAdmission() async throws {
        let macs = SyncTestMacs()
        let found = try await macs.found("A")
        try await macs.append(macs.add("B"), by: "A")
        let removeB = try await macs.append(removal(macs.admission("B"), 2, exposure: .lostOrOutOfControl), by: "A", to: ["A"])
        let same = try await macs.append(rotation(2), by: "A", after: removeB, to: ["A"])
        let skip = try await macs.append(rotation(4), by: "A", after: removeB, to: ["A"])
        let addC = try await macs.append(macs.add("C"), by: "A", after: removeB)
        try await macs.append(rotation(3), by: "C", to: ["A", "C"])
        let leaveC = try await macs.append(.leave(.leaveSync, finalHead: nil), by: "C")
        try await macs.append(rotation(4, leaves: [leaveC]), by: "A", to: ["A"])
        let chain = try macs.chain()
        assertRefusals(chain, [(same, .wrongEpoch), (skip, .wrongEpoch)])
        let state = chain.state
        XCTAssertEqual(state.newestEpoch, 4)
        let (b, c) = (try macs.admission("B"), try macs.admission("C"))
        XCTAssertEqual(state.epochRange(of: found.digest), 1...4)
        XCTAssertEqual(state.epochRange(of: b), 1...1)
        XCTAssertEqual(state.epochRange(of: c), 2...3)
        XCTAssertNil(state.epochRange(of: T.digest("stranger")))

        // An envelope holds the newest epoch after its statement and none above it.
        XCTAssertTrue(chain.acceptsEnvelopeEpochs([1], listedBy: found.digest))
        XCTAssertFalse(chain.acceptsEnvelopeEpochs([1, 2], listedBy: found.digest))
        XCTAssertFalse(chain.acceptsEnvelopeEpochs([], listedBy: found.digest))
        XCTAssertTrue(chain.acceptsEnvelopeEpochs([2], listedBy: removeB.digest))
        XCTAssertTrue(chain.acceptsEnvelopeEpochs([1, 2], listedBy: addC.digest))
        XCTAssertFalse(chain.acceptsEnvelopeEpochs([1], listedBy: addC.digest))
        XCTAssertFalse(chain.acceptsEnvelopeEpochs([2, 3], listedBy: addC.digest))
        XCTAssertFalse(chain.acceptsEnvelopeEpochs([0, 2], listedBy: addC.digest))
        XCTAssertFalse(chain.acceptsEnvelopeEpochs([2], listedBy: skip.digest))
        // In use: the newest, current items' wraps and current members' heads; departed heads do not count.
        XCTAssertEqual(state.epochsInUse(itemWrapEpochs: [1, 1, 9], headEpochs: [found.digest: 2, b: 3, c: 3]), [1, 2, 4])
        XCTAssertEqual(state.epochsInUse(itemWrapEpochs: [], headEpochs: [:]), [4])
    }

    func testForksFreezeUntilAChoiceAndAChoiceIgnoresTheMacsItRemoved() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let addC = try await macs.append(macs.add("C"), by: "A")
        let removeB = try await macs.append(removal(macs.admission("B"), 2), by: "A", to: ["A", "C"])
        let removeA = try await macs.append(removal(macs.admission("A"), 2), by: "B", after: addC, to: ["B", "C"])
        let onRejected = try await macs.append(macs.add("D"), by: "B", after: removeA)
        let fork = SyncChain.Fork(predecessor: addC.digest, children: [removeA.digest, removeB.digest].sorted(), followed: nil,
                                  isChosen: false)
        var chain = try macs.chain()
        XCTAssertEqual(chain.forks, [fork])
        XCTAssertEqual(chain.tip, addC)
        XCTAssertEqual(chain.branch(of: removeB.digest), .competing)
        XCTAssertEqual(chain.branch(of: addC.digest), .followed)
        // Without a choice the Mac keeps to the branch it followed, still frozen.
        chain = try macs.chain(following: removeB.digest)
        XCTAssertEqual(chain.tip, removeB)
        XCTAssertEqual(chain.forks, [.init(predecessor: addC.digest, children: fork.children, followed: removeB.digest, isChosen: false)])
        XCTAssertTrue(chain.hasOpenFork)
        XCTAssertEqual(chain.branch(of: onRejected.digest), .competing)
        // A choice resolves the fork, and the other branch is rejected.
        chain = try macs.chain(chosen: [removeB.digest])
        XCTAssertEqual(chain.tip, removeB)
        XCTAssertFalse(chain.hasOpenFork)
        XCTAssertEqual(chain.branch(of: removeA.digest), .rejected)
        XCTAssertEqual(chain.branch(of: onRejected.digest), .rejected)
        XCTAssertNil(chain.branch(of: T.digest("stranger")))

        // B, which the chosen branch removed, forks again at an older position: ignored after the
        // choice, one more open fork without it.
        let olderByB = try await macs.append(rotation(2), by: "B", after: addB, to: ["A", "B"])
        chain = try macs.chain(chosen: [removeB.digest])
        XCTAssertEqual(chain.tip, removeB)
        XCTAssertFalse(chain.hasOpenFork)
        XCTAssertEqual(chain.ignored, [olderByB.digest, removeA.digest])
        XCTAssertEqual(chain.branch(of: olderByB.digest), .rejected)
        // What a branch shares with the path is found though neither fork is listed any more.
        XCTAssertEqual(chain.forks, [])
        XCTAssertEqual(chain.sharedState(with: onRejected.digest)?.digest, addC.digest)
        XCTAssertEqual(chain.sharedState(with: olderByB.digest)?.members.count, 2)
        XCTAssertEqual(chain.sharedState(with: addB.digest)?.digest, addB.digest)
        XCTAssertNil(chain.sharedState(with: T.digest("stranger")))
        chain = try macs.chain(following: removeB.digest)
        XCTAssertEqual(chain.forks.map(\.predecessor), [addB.digest, addC.digest])
        XCTAssertEqual(chain.ignored, [])
        // A Mac the chosen branch did not remove still makes a fork the person must decide.
        let olderByA = try await macs.append(rotation(2), by: "A", after: addB, to: ["A", "B"])
        chain = try macs.chain(chosen: [removeB.digest], following: removeB.digest)
        XCTAssertEqual(chain.tip, removeB)
        XCTAssertTrue(chain.hasOpenFork)
        XCTAssertEqual(chain.ignored, [olderByB.digest, removeA.digest])
        XCTAssertEqual(chain.forks, [.init(predecessor: addB.digest, children: [addC.digest, olderByA.digest].sorted(),
                                           followed: addC.digest, isChosen: false)])
    }

    func testAChoiceIgnoresOnlyTheMacsItsBranchRemoves() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        for name in ["B", "C", "D"] { try await macs.append(macs.add(name), by: "A") }
        let addC = macs.statements[2]
        let addD = macs.statements[3]
        let removeB = try await macs.append(removal(macs.admission("B"), 2), by: "A", to: ["A", "C", "D"])
        let removeA = try await macs.append(removal(macs.admission("A"), 2), by: "B", after: addD, to: ["B", "C", "D"])
        // On the chosen branch C and D rotate side by side, a fork no one chose; along C's side A
        // removes D, and C leaves.
        let byC = try await macs.append(rotation(3), by: "C", after: removeB, to: ["A", "C", "D"])
        let byD = try await macs.append(rotation(3), by: "D", after: removeB, to: ["A", "C", "D"])
        let removeD = try await macs.append(removal(macs.admission("D"), 4), by: "A", after: byC, to: ["A", "C"])
        let leaveC = try await macs.append(.leave(.leaveSync, finalHead: nil), by: "C", after: removeD)
        // C left rather than being removed, so its fork at an older position still needs the person.
        let olderByC = try await macs.append(rotation(2), by: "C", after: addC, to: ["A", "B", "C"])
        let chain = try macs.chain(chosen: [removeB.digest], following: leaveC.digest)
        XCTAssertEqual(chain.tip, leaveC)
        // B's Remove is on the chosen branch; D's lies below the unchosen fork at removeB, so it
        // cannot hide that fork.
        XCTAssertEqual(chain.ignored, [removeA.digest])
        XCTAssertEqual(chain.forks, [
            .init(predecessor: addC.digest, children: [addD.digest, olderByC.digest].sorted(), followed: addD.digest, isChosen: false),
            .init(predecessor: removeB.digest, children: [byC.digest, byD.digest].sorted(), followed: byC.digest, isChosen: false),
        ])
        XCTAssertTrue(chain.hasOpenFork)
        XCTAssertEqual(chain.branch(of: byD.digest), .competing)
        XCTAssertEqual(chain.branch(of: olderByC.digest), .competing)
        XCTAssertEqual(chain.state.members.map(\.digest), [macs.found.digest])
    }

    func testARemoveBelowAnUnchosenForkNeverHidesIt() async throws {
        // A departed Mac hides the real Remove of itself, so this Mac followed its counter-Remove;
        // an unrelated choice earlier on the chain must not let that counter-Remove discard the
        // real one when it is saved again.
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let addC = try await macs.append(macs.add("C"), by: "A")
        let addD = try await macs.append(macs.add("D"), by: "A")
        let earlier = try await macs.append(rotation(2), by: "A", after: addB, to: ["A", "B"])
        let real = try await macs.append(removal(macs.admission("B"), 2), by: "C", after: addD, to: ["A", "C", "D"])
        let hostile = try await macs.append(removal(macs.admission("C"), 2), by: "B", after: addD, to: ["A", "B", "D"])
        let open = SyncChain.Fork(predecessor: addD.digest, children: [real.digest, hostile.digest].sorted(),
                                  followed: hostile.digest, isChosen: false)
        let chain = try macs.chain(chosen: [addC.digest], following: hostile.digest)
        XCTAssertEqual(chain.tip, hostile)
        XCTAssertEqual(chain.ignored, [])
        XCTAssertEqual(chain.forks, [
            .init(predecessor: addB.digest, children: [addC.digest, earlier.digest].sorted(), followed: addC.digest, isChosen: true),
            open,
        ])
        XCTAssertEqual(chain.forks.filter { !$0.isChosen }, [open])
        XCTAssertTrue(chain.hasOpenFork)
        XCTAssertEqual(chain.branch(of: real.digest), .competing)
        // The same without the earlier choice.
        XCTAssertEqual(try macs.chain(following: hostile.digest).forks.filter { !$0.isChosen }.map(\.predecessor),
                       [addB.digest, addD.digest])
    }

    func testTheMemberLimitAppliesToEachBranch() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        for name in ["B", "C", "D", "E", "F", "G"] { try await macs.append(macs.add(name), by: "A") }
        let base = try XCTUnwrap(macs.statements.last)
        let addH = try await macs.append(macs.add("H"), by: "A", after: base)
        let addI = try await macs.append(macs.add("I"), by: "B", after: base)
        let ninth = try await macs.append(macs.add("J"), by: "C", after: addH)
        let chain = try macs.chain(following: addH.digest)
        assertRefusals(chain, [(ninth, .memberLimit)])
        XCTAssertEqual(chain.state(after: addH.digest)?.members.count, 8)
        XCTAssertEqual(chain.state(after: addI.digest)?.members.count, 8)
        XCTAssertEqual(chain.forks.map(\.children), [[addH.digest, addI.digest].sorted()])
    }

    func testAJoiningMacFollowsItsAddsAncestryAndRefusesAForkAfterIt() async throws {
        let macs = SyncTestMacs()
        try await macs.found("A")
        let addB = try await macs.append(macs.add("B"), by: "A")
        let addC = try await macs.append(macs.add("C"), by: "A")
        let removeB = try await macs.append(removal(macs.admission("B"), 2), by: "A", to: ["A", "C"])
        try await macs.append(removal(macs.admission("A"), 2), by: "B", after: addC, to: ["B", "C"])
        let addD = try await macs.append(macs.add("D"), by: "A", after: removeB)
        let ancestry = try XCTUnwrap(SyncChain.ancestry(of: addD.digest, in: macs.statements.shuffled()))
        XCTAssertEqual(ancestry, [macs.found, addB, addC, removeB, addD].map(\.digest))
        var chain = try macs.chain(chosen: Set(ancestry), following: addD.digest)
        XCTAssertEqual(chain.tip, addD)
        XCTAssertFalse(chain.hasOpenFork)
        XCTAssertTrue(chain.state.isMember(addD.digest))
        let afterA = try await macs.append(rotation(3), by: "A", after: addD, to: ["A", "C", "D"])
        let afterC = try await macs.append(rotation(3), by: "C", after: addD, to: ["A", "C", "D"])
        chain = try macs.chain(chosen: Set(ancestry), following: addD.digest)
        XCTAssertTrue(chain.hasOpenFork)
        XCTAssertEqual(chain.forks.last, .init(predecessor: addD.digest, children: [afterA.digest, afterC.digest].sorted(),
                                               followed: nil, isChosen: false))
        XCTAssertNil(SyncChain.ancestry(of: addD.digest, in: macs.statements.filter { $0 != addC }))
        XCTAssertNil(SyncChain.ancestry(of: T.digest("stranger"), in: macs.statements))
    }
}
