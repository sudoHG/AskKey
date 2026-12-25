import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a choice says of the recovery key that stands after it (credential-sync spec → Freeze and branch choice → Choosing).
extension SyncFreezeTests {
    /// C had followed B's side. The key that it goes over to counts as unsaved if B's side had set another one, which may be the
    /// only one that the person has saved.
    func testAChoiceMayBringAKeyThatNobodyHasSaved() async throws {
        struct Case {
            /// Whether there was a key before the fork, and what became of it on each side.
            let before: Bool, left: Mac.KeyChange?, chosen: Mac.KeyChange?
            /// Of the key that stands then, if any.
            let isUnsaved: Bool?
        }
        let cases = [
            Case(before: true, left: .replace, chosen: nil, isUnsaved: true),
            Case(before: true, left: .replace, chosen: .replace, isUnsaved: true),
            Case(before: false, left: .set, chosen: .set, isUnsaved: true),
            Case(before: true, left: .replace, chosen: .remove, isUnsaved: nil),
            Case(before: false, left: .set, chosen: nil, isUnsaved: nil),
            // What stood on the side that C leaves was there before the fork, or nothing was.
            Case(before: true, left: nil, chosen: .replace, isUnsaved: false),
            Case(before: true, left: nil, chosen: nil, isUnsaved: false),
            Case(before: true, left: .remove, chosen: nil, isUnsaved: false),
        ]
        for goesOver in [true, false] {
            for test in cases {
                try await startOver()
                let name = "goes over \(goesOver): \(test)"
                let sides = try await sides { if test.before { try await $0[0].changeKey(.set) } }, c = sides.c
                if let left = test.left { try await sides.b.changeKey(left, seed: 6) }
                try await c.coordinator.refresh()
                let ofA = try await meet(sides) { a in
                    if let chosen = test.chosen { try await a.changeKey(chosen, seed: 7) } else { try await a.rotate() }
                }
                let kept = try await c.status.recoveryKey
                try await choose(goesOver ? ofA : sides.ofB, on: c)
                try await assertFreeze(nil, on: c)
                let key = try await c.status.recoveryKey
                if goesOver {
                    XCTAssertEqual(key?.isUnsaved, test.isUnsaved, name)
                } else {
                    XCTAssertEqual(key?.statement, kept?.statement, name)
                    XCTAssertNotEqual(key?.isUnsaved, true, name)
                }
                let unsaved = key.flatMap { $0.isUnsaved ? $0.statement : nil }
                XCTAssertEqual(try c.vault.syncRecoveryRows(current: nil).unsaved, unsaved.map { [$0] } ?? [], name)
                try await c.relaunch()
                try await c.coordinator.refresh()
                let after = try await c.status.recoveryKey
                XCTAssertEqual(after?.statement, key?.statement, name)
                XCTAssertEqual(after?.isUnsaved, key?.isUnsaved, name)
            }
        }
    }
}
