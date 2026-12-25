import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

@MainActor
extension SyncConflictViewModelTests {
    func testCheckedVersionsOfOneCredentialShareOneCall() async throws {
        let first = States.hold(1, credential: "shared")
        let second = States.hold(2, origin: 1, credential: "shared")
        try await open(SyncDecisions(isInLibrary: true, holds: [first, second]), [1: States.values, 2: States.allowed])
        XCTAssertEqual(model.sheet?.checked, [first, second])
        model.decide(.keep)
        try await wait("the end of the sheet") { model.sheet == nil }
        XCTAssertEqual(written, ["keep 1", "keep 2"])
        XCTAssertEqual(reasons, [SyncResolutionCopy.resolveReason])
        XCTAssertEqual(library.calls.filter { $0.hasPrefix("batch keep") }, ["batch keep 1,2"])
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
