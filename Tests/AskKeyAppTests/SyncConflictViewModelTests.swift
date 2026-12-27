import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What becomes of a choice, and of what was read for it, when it is made, refused, overtaken or left behind (#511).
@MainActor
final class SyncConflictViewModelTests: AskKeyAppTestCase {
    typealias States = SyncScreenStates

    /// Stands for the Vault. Its calls come from other threads.
    final class Library: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = SyncDecisions()
        private var storedSides: [Data: States.Sides] = [:]
        private var storedCalls: [String] = []
        private var storedWrites: [String] = []
        private var storedCompleted: [String] = []
        private var completedSides: Set<Data> = []
        private var storedRenamed: [SyncDigest] = []
        private var storedUnreadable: Set<Data> = []
        private var failures: [any Error] = []
        private var failureAfterWrite: (any Error)?
        private var gates: [String: DispatchSemaphore] = [:]
        private var sideGates: [Data: DispatchSemaphore] = [:]
        private var ranOnMain = false
        private var decided: ((inout SyncDecisions) -> Void)?

        private func locked<Value>(_ body: () throws -> Value) rethrows -> Value {
            lock.lock()
            defer { lock.unlock() }
            return try body()
        }

        var decisions: SyncDecisions {
            get { locked { stored } }
            set { locked { stored = newValue } }
        }
        var sides: [Data: States.Sides] {
            get { locked { storedSides } }
            set { locked { storedSides = newValue } }
        }
        /// The held changes whose sides the disk does not give.
        var unreadable: Set<Data> {
            get { locked { storedUnreadable } }
            set { locked { storedUnreadable = newValue } }
        }
        var calls: [String] { locked { storedCalls } }
        var writes: [String] { locked { storedWrites } }
        var completed: [String] { locked { storedCompleted } }
        func hasReadSides(_ token: Data) -> Bool { locked { completedSides.contains(token) } }
        /// The version that each rename was about.
        var renamed: [SyncDigest] { locked { storedRenamed } }
        var usedMainThread: Bool { locked { ranOnMain } }
        func count(_ call: String) -> Int { calls.filter { $0 == call }.count }

        /// The next writes and reveals throw these, one each.
        func fail(_ errors: any Error...) { locked { failures += errors } }
        func failAfterWrite(_ error: any Error) { locked { failureAfterWrite = error } }

        /// What else a decision on a held change changes.
        var whenDecided: ((inout SyncDecisions) -> Void)? {
            get { locked { decided } }
            set { locked { decided = newValue } }
        }

        /// `call` waits until `release` is called for it.
        func hold(_ call: String) { locked { gates[call] = DispatchSemaphore(value: 0) } }
        func release(_ call: String) {
            guard let gate = locked({ gates.removeValue(forKey: call) }) else { return }
            for _ in 0..<8 { gate.signal() }
        }
        func holdSides(_ token: Data) { locked { sideGates[token] = DispatchSemaphore(value: 0) } }
        func releaseSides(_ token: Data) { locked { sideGates.removeValue(forKey: token) }?.signal() }

        fileprivate func enter(_ call: String, token: Data? = nil) {
            let (gate, sideGate) = locked {
                storedCalls.append(call)
                ranOnMain = ranOnMain || Thread.isMainThread
                return (gates[call], token.flatMap { sideGates[$0] })
            }
            gate?.wait()
            sideGate?.wait()
        }

        fileprivate func failIfAsked() throws {
            if let error = locked({ failures.isEmpty ? nil : failures.removeFirst() }) { throw error }
        }

        fileprivate func read(_ token: Data) throws -> States.Sides {
            guard let sides = sides[token] else { throw SyncResolutionError.changed }
            return sides
        }

        var asCalls: SyncDecisionCalls {
            SyncDecisionCalls(
                list: { [self] in
                    let decisions = decisions
                    enter("list")
                    return decisions
                },
                conflictSides: { [self] conflict in
                    enter("sides", token: conflict.token)
                    let sides = try read(conflict.token).masked
                    _ = locked { completedSides.insert(conflict.token) }
                    return sides
                },
                heldSides: { [self] in
                    enter("sides")
                    if unreadable.contains($0.token) { throw CocoaError(.fileReadCorruptFile) }
                    guard $0.waitsFor == nil else { throw SyncResolutionError.notReady }
                    return $0.kind == .cleanup ? nil : try read($0.token).masked
                },
                revealConflict: { [self] conflict, _ in
                    enter("reveal")
                    try failIfAsked()
                    return try read(conflict.token).revealed
                },
                revealHeld: { [self] hold, _ in
                    enter("reveal")
                    try failIfAsked()
                    return try read(hold.token).revealed
                },
                freeName: { "\($0.name) (from \($0.macName ?? ""))" },
                resolve: { [self] conflict, choice, _ in
                    let call = "\(choice) \(conflict.token[0])"
                    enter(call)
                    try failIfAsked()
                    locked { storedCompleted.append(call) }
                },
                rename: { [self] collision, name, _ in
                    enter("rename \(name)")
                    locked { storedRenamed.append(collision.digest) }
                    try failIfAsked()
                },
                decide: { [self] holds, choice, _ in
                    let tokens = holds.map { String($0.token[0]) }.joined(separator: ",")
                    enter("batch \(choice) \(tokens)")
                    try failIfAsked()
                    try locked {
                        for hold in holds {
                            if hold.kind == .cleanup {
                                stored.holds.removeAll { $0.digest == hold.digest }
                                continue
                            }
                            guard hold.choices.contains(choice) else { continue }
                            storedWrites.append("\(choice) \(hold.token[0])")
                            stored.holds.removeAll { $0.digest == hold.digest }
                            if let error = failureAfterWrite {
                                failureAfterWrite = nil
                                decided?(&stored)
                                throw error
                            }
                        }
                        decided?(&stored)
                    }
                }, markRevoked: { _, _ in }, ignoreSetAside: { _ in })
        }
    }

    let library = Library()
    var answers: [ManagementAuthenticationResult] = []
    private(set) var reasons: [String] = []
    private(set) var activity = 0
    private var hasSession = true
    private(set) lazy var model = SyncConflictViewModel(calls: library.asCalls, hasSession: { [unowned self] in hasSession },
                                                        authenticate: { [unowned self] reason in
        reasons.append(reason)
        return answers.isEmpty ? .authenticated(.allow) : answers.removeFirst()
    }, noteActivity: { [unowned self] in activity += 1 })

    override func setUp() {
        super.setUp()
        AppLanguage.current = "en"
    }

    func wait(_ what: String = "", file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never came: \(what)", file: file, line: line)
    }

    /// Everything that was started has come back.
    func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait("an idle sheet", file: file, line: line) { model.sheet?.work == nil }
        // What a closed sheet had started may still be on its way.
        try await Task.sleep(for: .milliseconds(30))
    }

    /// `decisions` with the sides for each, and the first row's sheet open.
    func open(_ decisions: SyncDecisions, _ sides: [Int: States.Sides] = [:]) async throws {
        library.decisions = decisions
        library.sides = Dictionary(uniqueKeysWithValues: sides.map { (States.token($0), $1) })
        model.refresh()
        try await wait("the rows") { model.decisions == decisions }
        model.open(model.decisions.rows()[0])
        XCTAssertEqual(model.sheet?.work, .reading)
        try await settle()
    }

    func openConflict() async throws {
        try await open(SyncDecisions(isInLibrary: true, conflicts: [States.conflict(1)]), [1: States.values])
    }

    func openHeld() async throws {
        try await open(SyncDecisions(isInLibrary: true, holds: [States.hold(1, name: "A"), States.hold(2, name: "B"), States.hold(3, name: "C")]),
                       [1: States.values, 2: States.allowed, 3: States.components])
    }

    private var printed: String {
        var text = ""
        dump(model.sheet, to: &text)
        dump(model.decisions, to: &text)
        return text
    }

    func assertNoSecret(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        for secret in States.secrets { XCTAssertFalse(printed.contains(secret), "\(message) \(secret)", file: file, line: line) }
    }

    var feedback: String? { model.sheet?.feedback?.text }
    var written: [String] { library.writes }

    // MARK: A choice

    func testAChoiceIsWrittenOnceAfterOneAuthenticationAndClosesTheSheet() async throws {
        for choice in States.conflict(1).choices {
            try await openConflict()
            model.resolve(choice)
            XCTAssertEqual(model.sheet?.work, .acting)
            // Nothing else can begin meanwhile.
            model.resolve(.keepBoth)
            model.reveal()
            try await wait("the end of the sheet") { model.sheet == nil }
            XCTAssertEqual(library.count("\(choice) 1"), 1)
            XCTAssertEqual(reasons, [SyncResolutionCopy.resolveReason])
            reasons = []
        }
        XCTAssertFalse(library.usedMainThread)
        // The rows are read again.
        library.decisions = SyncDecisions(isInLibrary: true)
        try await openConflictThenDecide()
        try await wait("no more rows") { model.decisions.rows().isEmpty }
    }

    private func openConflictThenDecide() async throws {
        try await openConflict()
        library.decisions = SyncDecisions(isInLibrary: true)
        model.resolve(.keepThisMacs)
        try await wait("the end of the sheet") { model.sheet == nil }
    }

    func testACollisionIsRenamedToWhatStandsInTheField() async throws {
        try await open(SyncDecisions(collisions: [States.collision(1)]))
        XCTAssertEqual(model.name, "NAS (from MacBook Air)")
        library.fail(VaultError.credentialNameConflict("NAS"))
        model.name = "NAS"
        model.rename()
        try await settle()
        XCTAssertEqual(feedback, UserFacingCopy.message(for: VaultError.credentialNameConflict("NAS")))
        XCTAssertEqual(model.name, "NAS", "what was typed stays")
        model.name = "Office NAS"
        model.rename()
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(library.calls.filter { $0.hasPrefix("rename") }, ["rename NAS", "rename Office NAS"])
    }

    func testOnlyTheCheckedChangesAreDecidedAndTheOthersStay() async throws {
        try await openHeld()
        model.setChecked(States.digest(1), false)
        model.toggleTable(States.digest(3))
        model.decide(.keep)
        try await settle()
        XCTAssertEqual(written, ["keep 2", "keep 3"])
        XCTAssertEqual(reasons, [SyncResolutionCopy.resolveReason], "one authentication covers the checked changes")
        XCTAssertEqual(library.calls.filter { $0.hasPrefix("batch keep") }, ["batch keep 2,3"])
        XCTAssertEqual(model.sheet?.holds.map(\.name), ["A"])
        XCTAssertEqual(model.sheet?.checked, [], "the person took this one out")
        XCTAssertNil(model.sheet?.opened)
        XCTAssertNil(feedback)
        model.decide(.discard)
        XCTAssertNil(model.sheet?.work, "nothing is checked")
        model.setChecked(States.digest(1), true)
        model.decide(.discard)
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(written, ["keep 2", "keep 3", "discard 1"])
    }

    /// Authentication and a batch refusal leave every selected hold available for another attempt.
    func testARefusedBatchKeepsTheCheckedHoldsAndShowsItsError() async throws {
        try await openHeld()
        answers = [.cancelled]
        model.decide(.keep)
        try await settle()
        XCTAssertEqual(written, [])
        XCTAssertEqual(reasons.count, 1)
        XCTAssertEqual(feedback, "System authentication was cancelled; you can confirm again.")
        XCTAssertEqual(model.sheet?.checked.map(\.name), ["A", "B", "C"])
        for (error, sentence) in [(VaultError.credentialNameConflict("B"), UserFacingCopy.message(for: VaultError.credentialNameConflict("B"))),
                                  (SyncResolutionError.changed, "Something changed. Review it again.")] as [(any Error, String)] {
            library.fail(error)
            model.decide(.discard)
            try await settle()
            XCTAssertEqual(feedback, sentence)
            XCTAssertEqual(model.sheet?.checked.map(\.name), ["A", "B", "C"])
        }
        XCTAssertEqual(written, [])
        XCTAssertEqual(reasons.count, 3, "one authentication for each attempted batch")
    }

    func testBatchErrorRereadsHoldsThatRemainOpen() async throws {
        try await openHeld()
        let conflict = VaultError.credentialNameConflict("B")
        library.failAfterWrite(conflict)
        model.decide(.discard)
        try await settle()
        XCTAssertEqual(reasons, [SyncResolutionCopy.resolveReason])
        XCTAssertEqual(written, ["discard 1"])
        XCTAssertEqual(model.sheet?.holds.map(\.name), ["B", "C"])
        XCTAssertEqual(model.sheet?.checked.map(\.name), ["B", "C"])
        XCTAssertEqual(feedback, UserFacingCopy.message(for: conflict))
    }

    /// The next version of the same credential is about what the first decision leaves, so it is shown before it is decided.
    func testAChangeThatFollowsAnotherIsShownBeforeItIsDecided() async throws {
        let first = SyncDecisionWait.heldVersion(admission: States.digest(1), macName: States.air)
        try await open(SyncDecisions(isInLibrary: true, holds: [States.hold(1), States.hold(2, origin: 1, waitsFor: first)]),
                       [1: States.values, 2: States.allowed])
        XCTAssertEqual(model.sheet?.heldItems.map(\.canCheck), [true, false])
        XCTAssertEqual(model.sheet?.heldItems.map(\.fields.isEmpty), [false, true], "nobody knows yet what it changes")
        library.whenDecided = { $0.holds = [States.hold(2, origin: 1)] }
        model.decide(.keep)
        try await settle()
        XCTAssertEqual(written, ["keep 1"])
        XCTAssertEqual(model.sheet?.heldItems.map(\.setsAllow), [true])
        XCTAssertNil(feedback, "it was only not known yet")
        library.whenDecided = nil
        model.decide(.keep)
        XCTAssertNil(model.sheet?.work, "it is new to the person")
        model.setChecked(States.digest(2), true)
        model.decide(.keep)
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(written, ["keep 1", "keep 2"])
    }

    func testAnAuthenticationThatFailsWritesNothingAndSaysSo() async throws {
        try await openConflict()
        answers = [.cancelled, .failed]
        for sentence in ["System authentication was cancelled; you can confirm again.",
                         "System authentication didn't succeed; you can confirm again."] {
            model.resolve(.keepThisMacs)
            try await settle()
            XCTAssertEqual(feedback, sentence)
        }
        XCTAssertEqual(library.count("keepThisMacs 1"), 0)
        model.resolve(.keepThisMacs)
        XCTAssertNil(feedback, "it is about the last choice")
        try await wait("the end of the sheet") { model.sheet == nil }
    }

    func testAMatterThatChangedIsReadAgainAndHidesWhatWasRevealed() async throws {
        try await openConflict()
        model.reveal()
        try await settle()
        XCTAssertNotNil(model.sheet?.revealed)
        // The other Mac has changed it once more: another version, another token.
        library.decisions.conflicts = [States.conflict(1, name: "Deploy Key 2")].map { conflict in
            SyncConflict(itemID: conflict.itemID, credentialID: conflict.credentialID, source: Data([9]), kind: conflict.kind,
                         isLocalOnly: false, name: conflict.name, otherWriter: conflict.otherWriter, macName: conflict.macName,
                         waitsFor: nil, offersKeepBoth: true, token: States.token(9))
        }
        library.sides = [States.token(9): States.everything]
        library.fail(SyncResolutionError.changed)
        model.resolve(.keepTheOthers)
        try await settle()
        XCTAssertEqual(model.sheet?.feedback, States.changedNotice)
        assertNoSecret("after the change")
        XCTAssertEqual(model.sheet?.sides, [States.token(9): States.everything.masked])
        model.resolve(.keepTheOthers)
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(library.calls.filter { $0.hasPrefix("keepTheOthers") }, ["keepTheOthers 1", "keepTheOthers 9"])
    }

    func testWhatElseFailsLeavesTheSheetOpenWithASentence() async throws {
        try await openConflict()
        let failures: [(any Error, String)] = [
            (VaultError.credentialNameConflict("NAS"), UserFacingCopy.message(for: VaultError.credentialNameConflict("NAS"))),
            (SyncResolutionError.notReady, "That didn't work. Try again."), (CocoaError(.fileNoSuchFile), "That didn't work. Try again."),
        ]
        for (error, sentence) in failures {
            library.fail(error)
            model.resolve(.keepBoth)
            try await settle()
            XCTAssertEqual(feedback, sentence)
            XCTAssertNotNil(model.sheet?.sides[States.token(1)])
        }
    }

    func testAMatterThatIsDecidedAlreadyClosesTheSheet() async throws {
        try await openConflict()
        library.fail(SyncResolutionError.notOpen)
        model.resolve(.keepBoth)
        try await wait("the end of the sheet") { model.sheet == nil }
        // Also if that is found out only when it is read again.
        try await openHeld()
        library.fail(SyncResolutionError.changed)
        library.decisions = SyncDecisions(isInLibrary: true)
        model.decide(.keep)
        try await wait("the end of the sheet") { model.sheet == nil }
    }

    // MARK: Opening

    func testARowThatIsOutOfDateIsReadAgainBeforeItShows() async throws {
        try await openConflict()
        model.close()
        let row = model.decisions.rows()[0]
        library.decisions.conflicts = [States.conflict(1, .deletedThere)].map { conflict in
            SyncConflict(itemID: conflict.itemID, credentialID: conflict.credentialID, source: conflict.source, kind: conflict.kind,
                         isLocalOnly: false, name: conflict.name, otherWriter: conflict.otherWriter, macName: conflict.macName,
                         waitsFor: nil, offersKeepBoth: true, token: States.token(9))
        }
        library.sides = [States.token(9): States.deletedThere]
        model.open(row)
        try await settle()
        XCTAssertEqual(model.sheet?.sides, [States.token(9): States.deletedThere.masked])
        XCTAssertNil(feedback, "the person has seen nothing else")
        model.close()
        library.decisions.conflicts = []
        library.sides = [:]
        model.open(row)
        try await wait("the end of the sheet") { model.sheet == nil }
    }

    func testWhatCannotBeReadCannotBeDecided() async throws {
        library.decisions = SyncDecisions(conflicts: [States.conflict(1)])
        model.refresh()
        try await wait("the rows") { !model.decisions.rows().isEmpty }
        // It is still there, and still does not open.
        model.open(model.decisions.rows()[0])
        try await settle()
        XCTAssertEqual(feedback, "That didn't work. Try again.")
        XCTAssertEqual(model.sheet?.sides, [:])
        model.resolve(.keepBoth)
        XCTAssertNil(model.sheet?.work)
        model.close()
        // One held change does not keep the others back.
        library.unreadable = [States.token(1)]
        try await open(SyncDecisions(isInLibrary: true, holds: [States.hold(1, name: "A"), States.hold(2, name: "B")]), [1: States.values, 2: States.values])
        XCTAssertEqual(feedback, "That didn't work. Try again.")
        XCTAssertEqual(model.sheet?.heldItems.map(\.canCheck), [false, true])
        model.setChecked(States.digest(2), false)
        model.setChecked(States.digest(1), true)
        model.decide(.keep)
        XCTAssertNil(model.sheet?.work)
        XCTAssertEqual(reasons, [])
        model.setChecked(States.digest(2), true)
        library.unreadable = []
        model.decide(.keep)
        try await settle()
        XCTAssertEqual(written, ["keep 2"])
        XCTAssertNil(feedback)
        XCTAssertEqual(model.sheet?.heldItems.map(\.canCheck), [true])
        XCTAssertEqual(model.sheet?.checked, [], "the person has only seen now what it changes")
    }

    func testASheetThatIsClosedTakesNothingMore() async throws {
        library.hold("sides")
        library.decisions = SyncDecisions(conflicts: [States.conflict(1), States.conflict(2, name: "NAS")])
        library.sides = [States.token(1): States.values, States.token(2): States.everything]
        model.refresh()
        try await wait("the rows") { model.decisions.rows().count == 2 }
        model.open(model.decisions.rows()[0])
        try await wait("the read") { library.count("sides") == 1 }
        model.close()
        XCTAssertNil(model.sheet)
        // The next sheet does not get what the first one asked for.
        model.open(model.decisions.rows()[1])
        try await wait("the second read") { library.count("sides") == 2 }
        library.release("sides")
        try await settle()
        XCTAssertEqual(model.sheet?.sides.keys.map { $0 }, [States.token(2)])
        model.open(model.decisions.rows()[0])
        XCTAssertEqual(model.sheet?.subject, model.decisions.rows()[1].subject, "one sheet at a time")
    }

    // MARK: Reading

    func testAChangeDuringAReadAsksForOneMore() async throws {
        library.hold("list")
        model.refresh()
        try await wait("the read") { library.count("list") == 1 }
        library.decisions = SyncDecisions(conflicts: [States.conflict(1)])
        for _ in 1...5 { model.refresh() }
        XCTAssertEqual(library.count("list"), 1, "one at a time")
        library.release("list")
        try await wait("the change") { model.decisions.rows().count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(library.count("list"), 2)
        XCTAssertFalse(library.usedMainThread)
    }

    // MARK: The reveal

    func testOnlyTheOpenTableIsRevealedAndForgottenWithIt() async throws {
        try await openHeld()
        assertNoSecret("before the reveal")
        model.reveal()
        XCTAssertNil(model.sheet?.work, "no table is open")
        for forget in [{ self.model.hidePlaintext() }, { self.model.toggleTable(States.digest(2)) },
                       { self.model.toggleTable(States.digest(1)) }, { self.model.close() }] {
            if model.sheet?.opened != States.digest(2) { model.toggleTable(States.digest(2)) }
            model.reveal()
            try await settle()
            XCTAssertEqual(model.sheet?.revealed, States.revealed(2, States.allowed))
            forget()
            XCTAssertNil(model.sheet?.revealed)
            assertNoSecret("after it was closed")
        }
        XCTAssertNil(model.sheet)
        XCTAssertEqual(Set(reasons), [CredentialManagementCopy.revealReason])
        XCTAssertEqual(library.count("reveal"), 4)
    }

    func testARevealOfWhatChangedShowsNothing() async throws {
        try await openConflict()
        library.fail(SyncResolutionError.changed)
        model.reveal()
        try await settle()
        XCTAssertEqual(model.sheet?.feedback, States.changedNotice)
        assertNoSecret()
        answers = [.cancelled]
        model.reveal()
        try await settle()
        assertNoSecret()
        XCTAssertEqual(library.count("reveal"), 1)
    }

    // MARK: The end of the management session

    func testTheEndOfTheSessionForgetsEverything() async throws {
        try await openConflict()
        model.reveal()
        try await settle()
        XCTAssertTrue(printed.contains(States.ownSecret))
        hasSession = false
        model.endSession()
        XCTAssertNil(model.sheet)
        XCTAssertEqual(model.decisions, SyncDecisions())
        assertNoSecret()
        // Without a session nothing is read.
        let reads = library.count("list")
        model.refresh()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(library.count("list"), reads)
    }

    func testAReadThatReturnsAfterTheSessionIsDropped() async throws {
        try await openConflict()
        for call in ["reveal", "list"] {
            library.hold(call)
            let before = library.count(call)
            if call == "reveal" { model.reveal() } else { model.refresh() }
            try await wait(call) { library.count(call) == before + 1 }
            model.endSession()
            library.release(call)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertNil(model.sheet, call)
            XCTAssertEqual(model.decisions, SyncDecisions(), call)
            assertNoSecret(call)
        }
        // The next session reads for itself.
        model.refresh()
        try await wait("the rows") { model.decisions.rows().count == 1 }
    }

    func testASessionThatEndsBeforeTheAuthenticationWritesNothing() async throws {
        try await openConflict()
        var answer: CheckedContinuation<Void, Never>?
        let waiting = SyncConflictViewModel(calls: library.asCalls, hasSession: { true }, authenticate: { _ in
            await withCheckedContinuation { answer = $0 }
            return .authenticated(.allow)
        })
        waiting.refresh()
        try await wait("the rows") { !waiting.decisions.rows().isEmpty }
        waiting.open(waiting.decisions.rows()[0])
        try await wait("the sheet") { waiting.sheet?.work == nil }
        waiting.resolve(.keepBoth)
        try await wait("the authentication") { answer != nil }
        waiting.endSession()
        answer?.resume()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(library.count("keepBoth 1"), 0)
        XCTAssertNil(waiting.sheet)
    }
}
