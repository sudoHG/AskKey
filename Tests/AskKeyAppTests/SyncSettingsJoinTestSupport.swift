import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The joining Mac, B, with the page that its person sees. A's part is the test's. Synthetic values only.
@MainActor
class SyncSettingsJoinTestCase: SyncMergeFlowTestCase {
    private let previousLanguage = AppLanguage.current
    var pages: [SyncTestPage] = []

    override func tearDown() async throws {
        for page in pages { page.model.pageClosed() }
        pages = []
        try await super.tearDown()
        AppLanguage.current = previousLanguage
    }

    /// Opens B's page, and waits for its first read.
    func open(idleLimit: TimeInterval = Vault.managementSessionIdleLimit, line: UInt = #line) async throws -> SyncTestPage {
        let page = try SyncTestPage(b, idleLimit: idleLimit)
        pages.append(page)
        page.model.pageOpened(in: page.window)
        try await until("the page has read", line: line) { page.values.state != .undetermined }
        return page
    }

    /// B's sheet has the link that A shows, or `member`, and B has sent its request.
    func paste(_ page: SyncTestPage, after problem: SyncLinkProblem? = nil, from member: SyncServicesMac? = nil, line: UInt = #line) async throws {
        page.model.actions.joinLibrary?()
        XCTAssertEqual(page.join?.stage, .link(problem), line: line)
        try await pair(with: member) { link in
            page.model.joinActions.open(link)
            XCTAssertEqual(page.join?.stage, .connecting, line: line)
            try await self.until("B has sent its request", line: line) { page.join?.stage == .pairing(.waitingForChallenge) }
        }
    }

    /// Both codes are on their screens. Returns the other Mac's.
    func exchange(_ page: SyncTestPage, with member: SyncServicesMac? = nil, line: UInt = #line) async throws -> String {
        try await paste(page, from: member, line: line)
        let code = try await enrollment.consent().formatted
        guard case .pairing(.showingJoinerCode)? = page.join?.stage else { throw DeviceMessengerError.notAwaitingConfirmation }
        return code
    }

    /// The same, and B has confirmed. Its confirmation is stored, and on its way until the gate opens.
    func confirmOnTheWay(_ page: SyncTestPage, with member: SyncServicesMac? = nil, line: UInt = #line) async throws -> SyncGate {
        let code = try await exchange(page, with: member, line: line), gate = SyncGate()
        inbox.beforeSubmission = { if $0.kind == Int64(MessageKind.pairingConfirmation.rawValue) { await gate.pass() } }
        await page.model.enterMemberCode(code)
        await gate.arrived()
        inbox.beforeSubmission = nil
        XCTAssertEqual(try stored?.isUnsent, true, line: line)
        XCTAssertEqual(page.join, SyncJoinValues(stage: .waiting(.add)), line: line)
        return gate
    }

    /// B has confirmed in its sheet, which stays open, and waits for its Add.
    func confirm(_ page: SyncTestPage, line: UInt = #line) async throws {
        let code = try await exchange(page, line: line)
        await page.model.enterMemberCode(code)
        try await hasConfirmed()
        try await until("the sheet waits", line: line) { page.join == SyncJoinValues(stage: .waiting(.add)) && page.join(.waiting(.add)) }
    }

    func passUntil(_ page: SyncTestPage, _ step: SyncJoinStep, stop: SyncStop? = nil, line: UInt = #line) async throws {
        try await pass(5 * 60, line: line)
        try await until("the group says \(step)", line: line) { page.join(step, stop: stop) }
    }

    func row(_ text: String, stop: SyncStop? = nil, _ buttons: SyncSettingsPresentation.BegunButtons) -> SyncSettingsPresentation.Row {
        .begun(.init(text: text, isWarning: false), stop: stop.map(SyncSettingsPresentation.line(of:)), buttons)
    }
}

extension SyncTestPage {
    /// Whether the buttons are on that begin something. Nil unless their row is the last one.
    var canStart: Bool? { if case .start(let isEnabled, _)? = rows.last { isEnabled } else { nil } }
    var join: SyncJoinValues? { model.joinValues }
    var plan: SyncMergePlanValues? { if case .plan(let plan, _)? = join?.stage { plan } else { nil } }
    /// **Merge**, until it has returned.
    func merge() async { await model.merge(model.currentPlan, allowRemote: model.usesAllowRemote) }
    /// The group says that this Mac's join is there, and nothing else has begun.
    func join(_ step: SyncJoinStep, stop: SyncStop? = nil) -> Bool { values.begun == SyncBegun(step: .joining(step), stop: stop) }
}

/// Every step that a join shows from now on. `noted` runs with each, before what else waits for it.
@MainActor
final class SyncStepRecorder {
    private(set) var steps: [SyncJoinState.Step?] = []
    private let noted: (SyncJoinState.Step?) -> Void

    init(_ join: SyncEnrollmentJoin, noted: @escaping (SyncJoinState.Step?) -> Void = { _ in }) {
        self.noted = noted
        read(join)
    }

    private func read(_ join: SyncEnrollmentJoin) {
        let step = withObservationTracking { join.state?.step } onChange: { [weak self] in
            Task { @MainActor in self?.read(join) }
        }
        guard steps.last != .some(step) else { return }
        steps.append(step)
        noted(step)
    }
}
