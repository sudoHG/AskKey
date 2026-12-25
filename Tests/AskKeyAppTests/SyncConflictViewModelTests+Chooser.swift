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
        /// Each read waits with what it has found.
        var holdsReads = false
        private var held: CheckedContinuation<Void, Never>?

        func releaseRead() {
            held?.resume()
            held = nil
        }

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
                let fork = fork
                if holdsReads { await withCheckedContinuation { held = $0 } }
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

    private var list: SyncListChoice { States.choices(States.fork)[1] }
    private static let failed = DevicesPresentation.Notice(text: "That didn't work. Try again.", isWarning: true)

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
        chooser.choose(States.choices(next)[0])
        try await wait("the end of the sheet") { chooser.sheet == nil }
        XCTAssertEqual(library.chosen, [list.id, next.branches[0].child])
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
        XCTAssertEqual(chooser.sheet?.feedback, Self.failed)
        XCTAssertEqual(library.chosen, [])
    }

    /// One side has grown since the card was drawn, and a click on that card comes only now.
    func testACardThatIsOutOfDateChoosesNothing() async throws {
        let library = Coordinator(), chooser = makeChooser(library), card = list
        try await open(chooser)
        let grown = SyncChooserModel.Fork(branches: [States.fork.branches[0], States.branch(2, [0, 3], signers: [1], changes: [1])],
                                          ownAdmission: States.digest(0))
        library.fork = grown
        chooser.refresh()
        try await wait("the lists as they are now") { chooser.sheet?.lists == States.lists(grown) }
        XCTAssertEqual(States.choices(grown)[1].id, card.id)
        chooser.choose(card)
        XCTAssertFalse(chooser.isChoosing)
        XCTAssertEqual(chooser.sheet, .init(lists: States.lists(grown), feedback: States.changedNotice))
        chooser.choose(States.choices(grown)[1])
        XCTAssertNil(chooser.sheet?.feedback)
        try await wait("the choice") { !chooser.isChoosing }
        XCTAssertEqual(library.chosen, [card.id])
    }

    /// The coordinator has refused what the cards show. A read that began before that brings the same cards again.
    func testNothingCanBeChosenUntilTheListsWereReadAgain() async throws {
        let library = Coordinator(), chooser = makeChooser(library), other = SyncChooserModel.Fork(
            branches: [States.branch(1, [0], signers: [0]), States.fork.branches[1]], ownAdmission: States.digest(0))
        try await open(chooser)
        let reads = library.reads
        library.holdsReads = true
        chooser.refresh()
        try await wait("a read that takes long") { library.reads == reads + 1 }
        library.failures = [SyncCoordinatorError.changeNoLongerApplies]
        library.fork = other
        chooser.choose(list)
        try await wait("the refusal") { !chooser.isChoosing }
        let waiting = SyncChooserSheet.Content(lists: .waiting, feedback: States.changedNotice)
        XCTAssertEqual(chooser.sheet, waiting)
        chooser.choose(list)
        XCTAssertFalse(chooser.isChoosing)
        library.releaseRead()
        try await wait("the next read") { library.reads == reads + 2 }
        XCTAssertEqual(chooser.sheet, waiting, "the old cards")
        library.holdsReads = false
        library.releaseRead()
        try await wait("the new cards") { chooser.sheet?.lists == States.lists(other) }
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
        chooser.choose(States.choices(States.fork)[0])
        chooser.close()
        XCTAssertNil(chooser.sheet)
        XCTAssertTrue(chooser.isChoosing)
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
        library.fork = .init()
        library.free()
        try await wait("the choice") { !chooser.isChoosing }
        XCTAssertEqual(library.chosen, [list.id])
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
        try await wait("the failure") { chooser.sheet?.lists == .failed(Self.failed) }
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

    /// The sheet that is there when a choice fails has shown that it waits, so it also says why it failed.
    func testAChoiceThatFailsIsToldOnTheSheetThatWasOpenedAgain() async throws {
        let library = Coordinator(), chooser = makeChooser(library)
        try await open(chooser)
        (library.isBusy, library.failures) = (true, [SyncTransportError.networkUnavailable])
        chooser.choose(list)
        chooser.close()
        try await open(chooser)
        XCTAssertTrue(chooser.isChoosing)
        XCTAssertNil(chooser.sheet?.feedback)
        library.free()
        try await wait("the end of the choice") { !chooser.isChoosing }
        XCTAssertEqual(chooser.sheet?.feedback, Self.failed)
        XCTAssertEqual(library.chosen, [])
    }

    /// Whether the choice waits for the system authentication or for its turn. The next session hears nothing of it.
    func testTheEndOfTheSessionEndsTheChoice() async throws {
        for isAuthenticating in [true, false] {
            let library = Coordinator(), gate = SyncGate()
            var calls = SyncDecisionCalls.none, prompts = 0
            calls.fork = library.calls
            let model = SyncConflictViewModel(calls: calls, hasSession: { true }) { _ in
                prompts += 1
                if isAuthenticating, prompts == 1 { await gate.pass() }
                return .authenticated(.allow)
            }
            let chooser = model.chooser
            try await open(chooser)
            library.isBusy = !isAuthenticating
            library.failures = [SyncTransportError.networkUnavailable]
            chooser.choose(list)
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
            model.endSession()
            XCTAssertNil(chooser.sheet)
            XCTAssertFalse(chooser.isChoosing)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)

            try await open(chooser)
            XCTAssertFalse(chooser.isChoosing)
            if isAuthenticating { await gate.open() } else { library.free() }
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(library.failures.count, isAuthenticating ? 1 : 0, "it asks nobody after the prompt")
            XCTAssertEqual(chooser.sheet, .init(lists: States.lists(States.fork)))
            library.failures = []
            chooser.choose(list)
            try await wait("a choice of the new session") { !chooser.isChoosing }
            XCTAssertEqual(library.chosen, [list.id])
        }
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
        calls.waitForSecondClick = {}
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
