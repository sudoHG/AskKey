import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A sheet that stays open after a choice reads again what is open. What it then offers is about what the person sees (#511).
extension SyncConflictViewModelTests {
    /// The one item can have several, and any of them may come first.
    func testARetryIsAboutTheSameCollision() async throws {
        let shown = States.collision(1), other = States.collision(1, version: 2, mac: "iMac")
        try await open(SyncDecisions(collisions: [shown]))
        library.decisions.collisions = [other, shown]
        answers = [.cancelled]
        model.name = "Office NAS"
        model.rename()
        try await settle()
        XCTAssertEqual(feedback, "System authentication was cancelled; you can confirm again.")
        XCTAssertEqual(model.name, "Office NAS")
        model.rename()
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(library.renamed, [shown.digest])
    }

    func testAnotherCollisionInItsPlaceIsShownAsNew() async throws {
        let next = States.collision(1, version: 2, mac: "iMac")
        try await open(SyncDecisions(collisions: [States.collision(1)]))
        model.name = "Office NAS"
        library.decisions.collisions = [next]
        answers = [.cancelled]
        model.rename()
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .collision(next))
        XCTAssertEqual(model.sheet?.feedback, States.changedNotice)
        XCTAssertEqual(model.name, "NAS (from iMac)")
        XCTAssertEqual(library.renamed, [])
    }

    func testARetryIsAboutTheSameConflict() async throws {
        try await openConflict()
        model.reveal()
        try await settle()
        let shown = States.conflict(1), next = States.conflict(1, version: 2, mac: "iMac")
        library.sides[States.token(2)] = States.everything
        library.decisions.conflicts = [next, shown]
        answers = [.cancelled, .cancelled]
        model.resolve(.keepBoth)
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .conflict(shown))
        XCTAssertEqual(feedback, "System authentication was cancelled; you can confirm again.")
        XCTAssertNotNil(model.sheet?.revealed)
        // Only the newer one is left.
        library.decisions.conflicts = [next]
        model.resolve(.keepBoth)
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .conflict(next))
        XCTAssertEqual(model.sheet?.feedback, States.changedNotice)
        assertNoSecret("what was revealed is of the one before")
    }

    func testAChangedChoiceHidesRevealedContentsBeforeItReadsAgain() async throws {
        try await openConflict()
        model.reveal()
        try await settle()
        XCTAssertNotNil(model.sheet?.revealed)

        let reads = library.count("list")
        library.hold("list")
        defer { library.release("list") }
        library.fail(SyncResolutionError.changed)
        model.resolve(.keepTheOthers)
        try await wait("the reread") { model.sheet?.work == .rereading && library.count("list") == reads + 1 }
        XCTAssertNil(model.sheet?.revealed)
        library.release("list")
        try await settle()
        XCTAssertNil(model.sheet?.revealed)
        assertNoSecret("after the changed choice")
    }

    func testAChangeThatComesMeanwhileIsNotChecked() async throws {
        try await openHeld()
        XCTAssertEqual(model.sheet?.checked.map(\.name), ["A", "B", "C"])
        model.setChecked(States.digest(3), false)
        library.decisions.holds.append(States.hold(4, name: "D"))
        library.sides[States.token(4)] = States.allowed
        answers = [.cancelled]
        model.decide(.keep)
        try await settle()
        XCTAssertEqual(model.sheet?.holds.map(\.name), ["A", "B", "C", "D"])
        XCTAssertEqual(model.sheet?.heldItems.map(\.canCheck), [true, true, true, true])
        model.decide(.keep)
        try await settle()
        XCTAssertEqual(written, ["keep 1", "keep 2"])
        XCTAssertEqual(model.sheet?.holds.map(\.name), ["C", "D"])
        XCTAssertEqual(model.sheet?.checked, [])
    }

    func testTheSheetCanBeLeftWhileItReadsAgain() async throws {
        try await openConflict()
        library.hold("list")
        answers = [.cancelled]
        model.resolve(.keepBoth)
        try await wait("the read after it") { model.sheet?.work == .rereading }
        // Nothing can be chosen yet.
        model.resolve(.keepBoth)
        XCTAssertEqual(reasons.count, 1)
        model.close()
        library.release("list")
        try await settle()
        XCTAssertNil(model.sheet)
    }

    func testAWriteThatReturnsLateDoesNotCloseTheNextSheet() async throws {
        let first = States.conflict(1), second = States.conflict(2, name: "Second")
        try await open(SyncDecisions(conflicts: [first, second]), [1: States.values, 2: States.everything])
        library.hold("keepBoth 1")
        defer { library.release("keepBoth 1") }
        model.resolve(.keepBoth)
        try await wait("the first choice") { library.count("keepBoth 1") == 1 }

        model.close()
        model.open(model.decisions.rows()[1])
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .conflict(second))

        library.release("keepBoth 1")
        try await wait("the write returns") { library.completed == ["keepBoth 1"] }
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .conflict(second), "the old choice cannot close the new sheet")
    }

    func testAReadThatReturnsLateDoesNotReplaceTheNextSheet() async throws {
        let first = States.conflict(1), second = States.conflict(2, name: "Second")
        library.decisions = SyncDecisions(conflicts: [first, second])
        library.sides = [States.token(1): States.values, States.token(2): States.everything]
        library.holdSides(States.token(1))
        defer { library.releaseSides(States.token(1)) }
        model.refresh()
        try await wait("the rows") { model.decisions.rows().count == 2 }
        model.open(model.decisions.rows()[0])
        try await wait("the first read") { library.count("sides") == 1 }

        model.close()
        model.open(model.decisions.rows()[1])
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .conflict(second))
        library.releaseSides(States.token(1))
        try await wait("the first read returns") { library.hasReadSides(States.token(1)) }
        try await settle()
        XCTAssertEqual(model.sheet?.subject, .conflict(second), "the old read cannot replace the new sheet")
    }

    func testWhatThePersonDoesOnASheetIsActivity() async throws {
        try await openHeld()
        XCTAssertEqual(activity, 0)
        let acts: [() -> Void] = [{ self.model.setChecked(States.digest(1), false) }, { self.model.toggleTable(States.digest(2)) },
                                  { self.model.hidePlaintext() }, { self.model.name = "Office NAS" }]
        for (index, act) in acts.enumerated() {
            act()
            XCTAssertEqual(activity, index + 1)
        }
    }
}
