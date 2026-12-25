import AskKeyDevicesTestSupport
import AskKeyTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// One session after another, and what of each may outlive it.
extension SyncEnrollmentMemberTests {
    private enum Step: String, CaseIterable {
        case prepare = "the account is asked for", library = "the library is read", link = "the card is published"
        case prompt = "the system asks"
    }

    /// The person closes a session while one of its steps is out, and opens another at once. What the step brings when it comes
    /// back is not the second one's.
    func testAStepThatComesBackLate() async throws {
        for step in Step.allCases {
            for side in Side.allCases where step != .library || side == .member {
                let (a, b) = try await pair(side), gate = SyncGate(), name = "\(step.rawValue), \(side.rawValue)"
                let start = { Task { await a.enrollment.start() } }
                let first: Task<Void, Never>
                var release: () async -> Void = { await gate.open() }, joiner: SyncEnrollmentPairing?
                switch step {
                case .prepare:
                    a.mac.backend.accountState = .temporarilyUnavailable
                    await a.devices.refreshAccount()
                    a.mac.backend.accountState = .available(userRecordName: Mac.account)
                    a.mac.backend.accountAnswerGate = { await gate.pass() }
                    first = start()
                    await gate.arrived()
                    a.mac.backend.accountAnswerGate = nil
                case .library:
                    let hold = a.hold(.fetch)
                    first = start()
                    await hold.reached()
                    release = { await hold.release() }
                case .link:
                    inbox.beforeSubmission = { _ in await gate.pass() }
                    first = start()
                    await gate.arrived()
                    inbox.beforeSubmission = nil
                case .prompt:
                    await a.enrollment.start()
                    let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing))
                    try await pairing.memberSide.enterCode(try await pairing.exchangeToCodes().formatted)
                    joiner = pairing.joinerSide
                    a.script.duringAuthentication = { await gate.pass() }
                    first = Task {
                        await self.assertThrows(DeviceMessengerError.sessionEnded) { try await a.enrollment.consent(allowRemote: true) }
                    }
                    await gate.arrived()
                    a.script.duringAuthentication = nil
                }
                await a.enrollment.cancel()
                XCTAssertEqual(a.enrollment.state, .idle, name)
                await joiner?.cancel()
                let second = start()
                try await until("the second one has begun: \(name)") { a.enrollment.pairing != nil }
                await release()
                await first.value
                await second.value
                XCTAssertEqual(a.enrollment.state, .pairing, name)
                let result = try await confirmTheOpenOne(a, b)
                try await take(a)
                try await assertItIsAdded(a, b, result, name)
                XCTAssertEqual(try a.mac.vault.syncBinding()?.libraryID, result.libraryID.rawValue, name)
                XCTAssertEqual(a.prompts, step == .prompt ? 2 : 1, name)
            }
        }
    }

    /// The codes are in the session, and go with it, however it ends.
    func testNothingKeepsASessionThatHasEnded() async throws {
        let (a, b) = try await pair(.founder), gate = SyncGate()
        a.mac.backend.accountState = .temporarilyUnavailable
        await a.devices.refreshAccount()
        a.mac.backend.accountAnswerGate = { await gate.pass() }
        let start = Task { await a.enrollment.start() }
        await gate.arrived()
        weak var pairing = a.enrollment.pairing
        XCTAssertNotNil(pairing)
        a.mac.backend.accountAnswerGate = nil
        await gate.open()
        await start.value
        XCTAssertEqual(a.enrollment.state, .refused(.enrollment(.devices(.accountUnavailable(.temporarilyUnavailable)))))
        try await until("the refused one is gone") { pairing == nil }

        a.mac.backend.accountState = .available(userRecordName: Mac.account)
        await a.enrollment.start()
        pairing = a.enrollment.pairing
        XCTAssertNotNil(pairing)
        await a.enrollment.cancel()
        try await until("the cancelled one is gone") { pairing == nil }

        try await confirm(a, b)
        pairing = a.enrollment.pairing
        XCTAssertNotNil(pairing)
        try await take(a)
        try await until("the one that succeeded is gone") { pairing == nil }
    }

    func testAConsentIsGivenOnce() async throws {
        let (a, b) = try await pair(.member)
        await a.enrollment.start()
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing))
        let result = try await pairing.confirm {
            try await a.enrollment.consent(allowRemote: true)
            await self.assertThrows(DeviceMessengerError.confirmationInProgress) { try await a.enrollment.consent(allowRemote: true) }
        }
        XCTAssertEqual(a.prompts, 1)
        try await take(a)
        try await assertItIsAdded(a, b, result)
    }

    /// The other Mac has confirmed before the member's `consent` returns. The enrollment has the consent, which stays.
    func testAConfirmationBeforeTheConsentReturns() async throws {
        let (a, b) = try await pair(.member)
        await a.enrollment.start()
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing)), other = pairing.joinerSide
        try await pairing.memberSide.enterCode(try await pairing.exchangeToCodes().formatted)
        let messenger = try XCTUnwrap(a.devices.services?.messenger), identity = pairing.joiner.mac.identity, isLooking = Flag()
        let confirming = Task {
            try await messenger.onceCode2IsShown(isLooking) { code, store in
                try await other.enterCode(code.formatted)
                let result = try await other.perform { messenger, _, attempt in
                    try await messenger.confirmSyncEnrollment(approvalReason: "synthetic", attempt: attempt) { _ in identity }
                }
                await other.finish()
                try await store(result)
                return result
            }
        }
        try await until("it looks for code 2") { isLooking.isRaised }
        try await a.enrollment.consent(allowRemote: true)
        XCTAssertNil(a.enrollment.pairing, "it has ended before that returned")
        let result = try await confirming.value
        try await assertItIsAdded(a, b, result)
        XCTAssertEqual(a.prompts, 1)
    }
}

private extension DeviceMessenger {
    typealias Store = @Sendable (SyncEnrollmentResult) async throws -> Void

    /// Runs `body` as soon as code 2 is there, with what the member does with a confirmation. Nobody else gets into this actor
    /// before that, or until it has returned: while another call is at work here, the next look is in the queue already.
    func onceCode2IsShown<T: Sendable>(_ isLooking: Flag, _ body: @escaping @Sendable (PairingCode, Store) async throws -> T) async throws -> T {
        let end = ContinuousClock.now + .seconds(20)
        return try await withCheckedThrowingContinuation { look(until: end, isLooking, body, $0) }
    }

    private func look<T: Sendable>(until end: ContinuousClock.Instant, _ isLooking: Flag,
                                   _ body: @escaping @Sendable (PairingCode, Store) async throws -> T, _ answer: CheckedContinuation<T, any Error>) {
        if case .showingMemberCode(let code, _)? = syncEnrollmentPhase, let store = syncEnrollment?.onConfirmation {
            return answer.resume(with: Result { try Self.wait { try await body(code, store) } })
        }
        guard ContinuousClock.now < end else { return answer.resume(throwing: CancellationError()) }
        // It is queued here before this returns. `Task.yield` would leave the queue for a moment, and this is about that one.
        Task { look(until: end, isLooking, body, answer) }
        _ = isLooking.raise()
    }

    private static func wait<T: Sendable>(for body: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0), answer = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
        Task.detached {
            let result: Result<T, any Error>
            do { result = .success(try await body()) } catch { result = .failure(error) }
            answer.withLock { $0 = result }
            done.signal()
        }
        guard done.wait(timeout: .now() + 20) == .success, let result = answer.withLock({ $0 }) else { throw CancellationError() }
        return try result.get()
    }
}
