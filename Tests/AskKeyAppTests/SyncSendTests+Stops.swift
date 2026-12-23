import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A cycle that stops anywhere, and an answer that never comes (credential-sync spec → Seam 3).
extension SyncSendTests {
    // MARK: Stops

    /// A with a bit of everything to send: an edit that will meet B's, a Hide, a deletion, a Keep Both, a new credential and a
    /// new group.
    private func busy() async throws -> [Mac] {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        for name in ["both", "edit", "gone", "hide"] { try a.create("SYNTHETIC-\(name)", permission: .allowed) }
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        try b.change("SYNTHETIC-both", to: "synthetic-b")
        try await b.sync()
        try a.change("SYNTHETIC-both", to: "synthetic-a")
        try await a.sync()
        try a.decide(.keepBoth)
        try b.change("SYNTHETIC-edit", to: "synthetic-b")
        try await b.sync()

        try a.change("SYNTHETIC-edit", to: "synthetic-a")
        try a.set("SYNTHETIC-hide", .hidden)
        try a.delete("SYNTHETIC-gone")
        try a.create("SYNTHETIC-new", group: "SYNTHETIC-GROUP")
        try a.vault.createCredentialGroup("SYNTHETIC-EMPTY", using: .allow)
        a.clock.advance(by: 60)
        return macs
    }

    private func assertSettles(_ macs: [Mac], _ message: String, line: UInt = #line) async throws {
        try await assertConflict(on: try macs[1].item("SYNTHETIC-edit"), macs, message, line: line)
        try macs[0].decide(.keepThisMacs)
        try await assertSame(macs, ["SYNTHETIC-both (copy 1) = synthetic-b, allowed", "SYNTHETIC-both = synthetic-a, allowed",
                                    "SYNTHETIC-edit = synthetic-a, allowed", "SYNTHETIC-hide = synthetic-value, hidden",
                                    "SYNTHETIC-new = synthetic-value, ask", "group SYNTHETIC-EMPTY", "group SYNTHETIC-GROUP"],
                             message, line: line)
        XCTAssertEqual(try macs[1].credentials.filter { $0.hasSuffix("(deleted)") }.count, 1, message, line: line)
    }

    /// The App stops after each commit of the cycle in turn, or the gate closes after it, and nothing goes after that. The
    /// next cycle, of a new coordinator after a stop, ends where an undisturbed one does, on both Macs.
    private func endAfterCommits(from first: Int, closingTheGate: Bool) async throws {
        let undisturbed = try await busy(), counting = SyncCommitObserver()
        try undisturbed[0].observe(counting)
        try await undisturbed[0].sync()
        try undisturbed[0].stopObserving(counting)
        XCTAssertGreaterThan(counting.count, 20)
        try await assertSettles(undisturbed, "undisturbed")
        for last in stride(from: first, to: counting.count, by: 4) {
            try await startOver()
            let macs = try await busy(), a = macs[0], access = a.vault.deviceAccess
            let what = "\(closingTheGate ? "closed" : "stopped") after \(last) commits"
            let observer = closingTheGate ? SyncCommitObserver { if $0 == last { access.invalidateAccount() } } : .init(allowing: last)
            try a.observe(observer)
            do { try await a.sync() } catch {}
            XCTAssertEqual(observer.count, last, what)
            try a.stopObserving(observer)
            if closingTheGate { a.openGate() } else { try await a.relaunch() }
            try await assertSettles(macs, what)
        }
    }

    func testAStopAfterAnyCommit() async throws { try await endAfterCommits(from: 0, closingTheGate: false) }
    func testAStopAfterAnyCommitShiftedByOne() async throws { try await endAfterCommits(from: 1, closingTheGate: false) }
    func testAStopAfterAnyCommitShiftedByTwo() async throws { try await endAfterCommits(from: 2, closingTheGate: false) }
    func testAStopAfterAnyCommitShiftedByThree() async throws { try await endAfterCommits(from: 3, closingTheGate: false) }
    func testAGateThatClosesAfterAnyCommit() async throws { try await endAfterCommits(from: 1, closingTheGate: true) }
    func testAGateThatClosesAfterAnyCommitShiftedByTwo() async throws { try await endAfterCommits(from: 3, closingTheGate: true) }

    /// The gate closes while CloudKit works on a batch, and opens again before the answer comes: the answer changes nothing
    /// here, and the next fetch confirms what was saved.
    func testAnAnswerAfterTheGateClosedChangesNothing() async throws {
        for reopens in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), id = try a.create("SYNTHETIC-ONE")
            let hold = a.transport.holdNext(.send, ignoringCancel: true), coordinator = a.coordinator!
            let turn = Task { try await coordinator.sendBatch() }
            await hold.reached()
            a.vault.deviceAccess.invalidateAccount()
            if reopens { a.openGate() }
            await hold.release()
            _ = await turn.result
            // Completeness ended with the gate, so nothing goes on either.
            if reopens { try await assertNothingGoes(a, log, "the gate has closed since") }
            XCTAssertEqual(try a.vault.syncBuiltVersions().map(\.handedOver), [true])
            XCTAssertNil(try a.vault.syncServerRecord(itemID: id))
            XCTAssertNotNil(try record(.item(id)))
            if !reopens { a.openGate() }
            log.clear()
            try await a.sync()
            XCTAssertEqual(log.items, [], "the fetch confirmed it")
            try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-value, ask"])
        }
    }

    /// The gate closes between two versions of one build. That is no failed build, and the turn ends.
    func testAGateThatClosesDuringABuildIsNoFailedBuild() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        for name in ["ONE", "TWO"] { try a.create("SYNTHETIC-\(name)") }
        a.identity.onMessageSignature { [vault = a.vault] in vault.deviceAccess.invalidateAccount() }
        await assertThrows(SyncTransportError.stalePermit) { try await a.coordinator.sendBatch() }
        a.identity.onMessageSignature(nil)
        a.openGate()
        let status = try await a.status
        XCTAssertFalse(status.isBuildFailing)
        XCTAssertEqual(try a.vault.syncBuiltVersions().count, 1)
        XCTAssertEqual(log.batches, [])
        try await assertSame(macs)
    }

    // MARK: Lost answers

    /// What A has just made and sends without hearing back.
    private enum Subject: CaseIterable { case edit, create, resolution, copy, keep, branch }
    /// What the person does before the next cycle.
    private enum Next: CaseIterable { case nothing, hide, unhide, delete, edit }

    /// Leaves A with `subject` to send, and returns all Macs and the credential's name.
    private func prepare(_ subject: Subject) async throws -> (macs: [Mac], name: String) {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], name = "SYNTHETIC-ONE"
        guard subject != .create else {
            try a.create(name, "synthetic-mine")
            return (macs, name)
        }
        try a.create(name)
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        guard subject != .edit else {
            try a.change(name, to: "synthetic-mine")
            return (macs, name)
        }
        if subject == .keep {
            try macs[2].change(name, to: "synthetic-mine")
            try await macs[2].sync()
            try await a.sync()
            try await b.remove(macs[2].admission)
            try await a.coordinator.refresh()
            try a.vault.decideSyncHold(try XCTUnwrap(a.vault.syncHolds().first), choice: .keep, renameSuffix: { "(\($0))" }, using: .allow)
            return ([a, b], name)
        }
        try b.change(name, to: "synthetic-other")
        try await b.sync()
        try a.change(name, to: "synthetic-mine")
        // The fetch builds the branch.
        try await a.coordinator.refresh()
        guard subject != .branch else { return (macs, name) }
        try await a.send()
        try a.decide(subject == .copy ? .keepBoth : .keepThisMacs)
        return (macs, subject == .copy ? "\(name) (copy 1)" : name)
    }

    /// Every way a send can end without an answer, with CloudKit having saved it and not, before each thing that the person
    /// may do next. Both Macs show the same library, and it is the one that the person last saw.
    private func loseAnswers(of subject: Subject) async throws {
        let ends: [SyncTransportError] = [.timedOut, .cancelled, .other, .networkUnavailable]
        // While a conflict is open, only a Hide is taken.
        let steps: [Next] = subject == .branch ? [.nothing, .hide] : Next.allCases
        for (index, next) in steps.enumerated() {
            for isSaved in [false, true] {
                try await startOver()
                let (macs, name) = try await prepare(subject), a = macs[0], end = ends[(index + (isSaved ? 2 : 0)) % ends.count]
                let what = "\(subject), \(end), saved: \(isSaved), then \(next)", log = try await a.logged(isFresh: true)
                let transport = a.transport!
                log.onSend { if $0.saves.contains(where: { $0.name.recordType == .item }) { transport.failNext(.send, with: end, after: isSaved ? 200 : 0) } }
                try await a.send()
                log.onSend(nil)
                XCTAssertGreaterThan(log.items.count, 0, what)
                XCTAssertFalse(try a.isIdle, what)

                switch next {
                case .nothing: break
                case .hide: try a.set(name, .hidden)
                case .unhide:
                    try a.set(name, .hidden)
                    try a.set(name, .ask)
                case .delete: try a.delete(name)
                case .edit: try a.change(name, to: "m")
                }
                a.clock.advance(by: 60)
                if subject == .branch {
                    for _ in 0..<3 { for mac in macs { try await mac.sync() } }
                    XCTAssertEqual(try a.vault.syncConflicts().count, 1, what)
                    try a.decide(.keepThisMacs)
                }
                let value = subject == .copy ? "synthetic-other" : "synthetic-mine"
                var expected = switch next {
                case .nothing, .unhide: ["\(name) = \(value), ask"]
                case .hide: ["\(name) = \(value), hidden"]
                case .delete: [String]()
                case .edit: ["\(name) = m, ask"]
                }
                if subject == .copy { expected.append("SYNTHETIC-ONE = synthetic-mine, ask") }
                try await assertSame(macs, expected, what)
            }
        }
    }

    func testALostAnswerToAnEdit() async throws { try await loseAnswers(of: .edit) }
    func testALostAnswerToANewCredential() async throws { try await loseAnswers(of: .create) }
    func testALostAnswerToAResolution() async throws { try await loseAnswers(of: .resolution) }
    func testALostAnswerToTheCopyOfKeepBoth() async throws { try await loseAnswers(of: .copy) }
    func testALostAnswerToAKeep() async throws { try await loseAnswers(of: .keep) }
    func testALostAnswerToABranch() async throws { try await loseAnswers(of: .branch) }

    /// A relaunch forgets which send had no answer, and offers the version again.
    func testARelaunchOffersEverythingAgain() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        var log = try await a.logged()
        let id = try a.create("SYNTHETIC-ONE")
        a.transport.failNext(.send, with: .timedOut)
        try await a.send()
        log = try await a.logged(isFresh: true)
        try await a.send()
        XCTAssertEqual(log.items, [[.item(id)]])
        try await assertSame(macs)
    }

    /// The first complete fetch after a start comes before anything is sent, a restriction too, and that then goes first.
    func testARestrictionBeforeTheFirstFetchWaitsForIt() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for name in ["one", "two"] { try a.create("SYNTHETIC-\(name)") }
        try await assertSame(macs)
        await a.coordinator.stop()
        try a.set("SYNTHETIC-two", .hidden)
        try a.change("SYNTHETIC-one", to: large())
        try await a.relaunch()
        let goesOn = try await a.coordinator.sendBatch()
        XCTAssertFalse(goesOn)
        let log = try await a.logged(isFresh: true)
        try await a.send()
        XCTAssertEqual(log.items, [[try name(a, "SYNTHETIC-two")], [try name(a, "SYNTHETIC-one")]])
        try await assertSame(macs)
    }

    /// A Hide while an asset goes up: it waits for that send, and goes next.
    func testAHideDuringAnUploadGoesNext() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged()
        try a.create("SYNTHETIC-HIDE", large())
        try a.create("SYNTHETIC-OTHER", large() + large())
        let hide = try name(a, "SYNTHETIC-HIDE"), hold = a.transport.holdNext(.send, at: .request), coordinator = a.coordinator!
        let first = Task { try await coordinator.sendBatch() }
        await hold.reached()
        try a.set("SYNTHETIC-HIDE", .hidden)
        await hold.release()
        let goesOn = try await first.value
        XCTAssertTrue(goesOn)
        XCTAssertEqual(log.items, [[hide]])
        _ = try await coordinator.sendBatch()
        XCTAssertEqual(log.items, [[hide], [hide]])
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-HIDE = \(large()), hidden"])
        try await a.send()
        try await assertSame(macs)
    }
}
