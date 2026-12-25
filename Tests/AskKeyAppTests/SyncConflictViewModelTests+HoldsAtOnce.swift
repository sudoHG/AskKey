import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

@MainActor
extension SyncConflictViewModelTests {
    func testCheckedVersionsOfOneCredentialShareOneCall() async throws {
        let first = States.hold(1, credential: "shared")
        let second = States.hold(2, on: 1, credential: "shared")
        try await open(SyncDecisions(isInLibrary: true, holds: [first, second]), [1: States.values, 2: States.allowed])
        XCTAssertEqual(model.sheet?.checked, [first, second])
        model.decide(.keep)
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(written, ["keep 1", "keep 2"])
        XCTAssertEqual(reasons, [SyncResolutionCopy.resolveReason])
        XCTAssertEqual(library.calls.filter { $0.hasPrefix("batch keep") }, ["batch keep 1,2"])
    }

    /// Keep of the credential changes what the branch of it stands against.
    func testACheckedChangeThatIsLeftWithOtherSidesIsReviewedAgain() async throws {
        let first = States.hold(1, name: "A"), branch = States.hold(2, .branch, name: "A", origin: 1), last = States.hold(3, name: "B")
        let changed = States.hold(2, .branch, version: 4, name: "A", origin: 1, discardDeletes: true)
        let decisions = SyncDecisions(isInLibrary: true, holds: [first, branch, last])
        for error in [nil, VaultError.credentialNameConflict("A")] {
            try await open(decisions, [1: States.values, 2: States.values, 3: States.values, 4: States.allowed])
            library.whenDecided = { $0.holds = [changed, last] }
            if let error { library.failAfterWrite(error) }
            model.decide(.keep)
            try await settle()
            XCTAssertEqual(model.sheet?.holds, [changed, last])
            XCTAssertEqual(model.sheet?.checked, [last], "what is as it was stays checked")
            if error == nil {
                XCTAssertEqual(model.sheet?.feedback, States.changedNotice)
            } else {
                XCTAssertNotNil(feedback)
                XCTAssertNotEqual(model.sheet?.feedback, States.changedNotice, "why it was left comes first")
            }
            model.close()
        }
    }

    func testKeepClosesACheckedCleanupInTheSameCall() async throws {
        let credential = States.hold(1, name: "Credential A")
        let cleanup = States.hold(2, .cleanup, name: "Credential B")
        try await open(SyncDecisions(isInLibrary: true, holds: [credential, cleanup]), [1: States.values])
        XCTAssertEqual(model.sheet?.checked, [credential, cleanup])
        model.decide(.keep)
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(written, ["keep 1"])
        XCTAssertEqual(reasons, [SyncResolutionCopy.resolveReason])
        XCTAssertEqual(library.calls.filter { $0.hasPrefix("batch keep") }, ["batch keep 1,2"])
    }
}
