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
