import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The choice at a fork, which may wait for ten minutes, and what the group does without a sheet (#511).
extension SyncConflictViewModelTests {
    /// Stands for the coordinator.
    @MainActor
    private final class Coordinator {
        var fork: SyncChooserModel.Fork? = States.fork
        var failures: [any Error] = []
        var readFailure: (any Error)?
        var hasSession = true
        var renewals = 0
        var reads = 0
        var chosen: [SyncDigest] = []
        var isBusy = false
        private var waiting: CheckedContinuation<Void, Never>?

        /// A fetch that ran has ended.
        func free() {
            isBusy = false
            waiting?.resume()
            waiting = nil
        }

        var calls: SyncChooserModel.Calls {
            .init(read: { [self] in
                reads += 1
                if let readFailure { throw readFailure }
                return fork
            }, choose: { [self] branch, _ in
                if isBusy { await withCheckedContinuation { waiting = $0 } }
                guard hasSession else { throw VaultError.managementAuthenticationRequired }
                if !failures.isEmpty { throw failures.removeFirst() }
                chosen.append(branch.child)
            }, keepSession: { [self] in
                renewals += 1
                return hasSession
            })
        }
    }

    private func makeChooser(_ library: Coordinator, _ answer: ManagementAuthenticationResult = .authenticated(.allow)) -> SyncChooserModel {
        SyncChooserModel(calls: library.calls, interval: .milliseconds(10)) { reason in
            XCTAssertEqual(reason, SyncChoiceCopy.reason)
            return answer
        }
    }

    private func open(_ chooser: SyncChooserModel) async throws {
        chooser.open()
        XCTAssertEqual(chooser.sheet, .init(), "nobody knows the lists yet")
        try await wait("the lists") { chooser.sheet?.lists != .waiting }
    }

    private var list: SyncDigest { States.fork.branches[1].child }

    func testAChoiceClosesTheSheetOrShowsTheNextFork() async throws {
        let library = Coordinator(), chooser = makeChooser(library)
        try await open(chooser)
        XCTAssertEqual(chooser.sheet?.lists, States.lists(States.fork))
        let next = SyncChooserModel.Fork(branches: [States.branch(3, [0], signers: [0]), States.branch(4, [1], signers: [1])], ownAdmission: States.digest(0))
        library.fork = next
        chooser.choose(list)
        XCTAssertTrue(chooser.isChoosing)
        try await wait("the next fork") { chooser.sheet?.lists == States.lists(next) }
        XCTAssertFalse(chooser.isChoosing)
        library.fork = .init()
        chooser.choose(next.branches[0].child)
        try await wait("the end of the sheet") { chooser.sheet == nil }
        XCTAssertEqual(library.chosen, [list, next.branches[0].child])
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
    }

    func testAListThatChangedIsReadAgain() async throws {
        let library = Coordinator(), chooser = makeChooser(library)
        try await open(chooser)
        library.failures = [SyncCoordinatorError.changeNoLongerApplies, SyncTransportError.networkUnavailable]
        let other = SyncChooserModel.Fork(branches: [States.branch(1, [0], signers: [0]), States.fork.branches[1]], ownAdmission: States.digest(0))
        library.fork = other
        chooser.choose(list)
        try await wait("the other list") { chooser.sheet?.lists == States.lists(other) && !chooser.isChoosing }
        XCTAssertEqual(chooser.sheet?.feedback, States.changedNotice)
        chooser.choose(list)
        XCTAssertNil(chooser.sheet?.feedback, "it is about the last choice")
        try await wait("the failure") { chooser.sheet?.feedback != nil }
        XCTAssertEqual(chooser.sheet?.feedback, .init(text: "That didn't work. Try again.", isWarning: true))
        XCTAssertEqual(library.chosen, [])
    }

    func testAnAuthenticationThatFailsChoosesNothing() async throws {
        for answer in [ManagementAuthenticationResult.cancelled, .failed] {
            let library = Coordinator(), chooser = makeChooser(library, answer)
            try await open(chooser)
            chooser.choose(list)
            try await wait("the sentence") { chooser.sheet?.feedback != nil && !chooser.isChoosing }
            XCTAssertEqual(chooser.sheet?.feedback?.isWarning, true)
            XCTAssertEqual(library.chosen, [])
        }
    }

    /// The fetch that a choice waits for may take longer than the session waits for a person.
    func testAChoiceThatWaitsKeepsTheSession() async throws {
        let library = Coordinator(), chooser = makeChooser(library)
        try await open(chooser)
        library.isBusy = true
        chooser.choose(list)
        let policy = SessionPolicy()
        var hasExpired = false
        policy.renew(timeout: 0.05) { hasExpired = true }
        let before = library.renewals
        try await wait("the Vault's session kept open") { library.renewals >= before + 10 }
        XCTAssertFalse(hasExpired)
        // Closing takes nothing back, and one choice waits at a time.
        chooser.choose(States.fork.branches[0].child)
        chooser.close()
        XCTAssertNil(chooser.sheet)
        XCTAssertTrue(chooser.isChoosing)
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
        library.fork = .init()
        library.free()
        try await wait("the choice") { !chooser.isChoosing }
        XCTAssertEqual(library.chosen, [list])
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        let after = library.renewals
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertLessThanOrEqual(library.renewals, after + 1)
        try await wait("the expiry that was put off") { hasExpired }
        XCTAssertNil(chooser.sheet)
    }

    func testAChoiceWithoutItsSessionChoosesNothing() async throws {
        let library = Coordinator(), chooser = makeChooser(library)
        try await open(chooser)
        library.isBusy = true
        chooser.choose(list)
        try await Task.sleep(for: .milliseconds(30))
        library.hasSession = false
        chooser.close()
        library.free()
        try await wait("the end of the choice") { !chooser.isChoosing }
        XCTAssertEqual(library.chosen, [])
        chooser.open()
        XCTAssertNil(chooser.sheet)
        library.hasSession = true
        try await open(chooser)
        XCTAssertEqual(chooser.sheet?.lists, States.lists(States.fork), "it is still there")
        XCTAssertNil(chooser.sheet?.feedback)
    }

    func testTheListsFollowTheStateOfSync() async throws {
        let library = Coordinator(), chooser = makeChooser(library)
        library.fork = nil
        chooser.open()
        try await wait("a read") { library.reads == 1 }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(chooser.sheet?.lists, .waiting, "nothing was fetched yet")
        library.readFailure = SyncTransportError.accountUnavailable
        chooser.refresh()
        try await wait("the failure") { chooser.sheet?.lists == .failed(.init(text: "That didn't work. Try again.", isWarning: true)) }
        (library.readFailure, library.fork) = (nil, States.fork)
        chooser.refresh()
        try await wait("the lists") { chooser.sheet?.lists == States.lists(States.fork) }
        library.fork = .init()
        chooser.refresh()
        try await wait("another Mac's choice") { chooser.sheet == nil }
        let reads = library.reads
        chooser.refresh()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(library.reads, reads, "nobody looks")
    }

    func testTheEndOfTheSessionClosesTheChooser() async throws {
        let library = Coordinator()
        var calls = SyncDecisionCalls.none
        calls.fork = library.calls
        let model = SyncConflictViewModel(calls: calls, hasSession: { true }, authenticate: { _ in .cancelled })
        try await open(model.chooser)
        model.endSession()
        XCTAssertNil(model.chooser.sheet)
    }

    // MARK: Without a sheet

    /// Calls of the group come from other threads.
    private final class Marked: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ text: String) { lock.withLock { stored.append(text + (Thread.isMainThread ? " on main" : "")) } }
        var all: [String] { lock.withLock { stored } }
    }

    private struct Refused: Error {}

    func testMarkAsRevokedAndIgnoreSayWhatFailed() async throws {
        let marked = Marked()
        var calls = SyncDecisionCalls.none
        calls.list = {
            marked.add("list")
            return SyncDecisions()
        }
        calls.markRevoked = { marked.add("revoked \($0 == States.digest(1)) \($1.map(\.component))") }
        calls.ignoreSetAside = { _ in marked.add("ignored") }
        let model = States.windowModel(decisions: calls) { ([], []) }
        await model.markSyncEntriesRevoked(States.digest(1), [States.entry(1, "NAS"), States.entry(1, "NAS", "API_KEY")])
        try await wait("the list") { marked.all == [#"revoked true ["VALUE", "API_KEY"]"#, "list"] }
        await model.ignoreSyncSetAsideRecords()
        XCTAssertEqual(marked.all.last, "ignored")
        XCTAssertNil(model.errorMessage)

        calls.markRevoked = { _, _ in throw Refused() }
        calls.ignoreSetAside = { _ in throw Refused() }
        let failing = States.windowModel(decisions: calls) { ([], []) }
        await failing.markSyncEntriesRevoked(States.digest(1), [])
        XCTAssertEqual(failing.errorMessage, UserFacingCopy.message(for: Refused()))
        failing.errorMessage = nil
        await failing.ignoreSyncSetAsideRecords()
        XCTAssertEqual(failing.errorMessage, UserFacingCopy.message(for: Refused()))
    }
}
