@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// One attempt at an enrollment pairing: what a call waited for reaches no later one, a failure on the way leaves the
/// session as it was, and the member's result is stored before kind 3 counts as processed.
final class SyncEnrollmentAttemptTests: XCTestCase {
    private func start(_ mac: SimulatedDevice, _ attempt: UUID) async throws -> SyncEnrollmentLink {
        try await mac.messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Studio Mac", attempt: attempt)
    }

    /// The signature of the challenge fails once. The request is still the first one when it comes again.
    func testAFailedChallengeLeavesTheRequestToBeProcessedAgain() async throws {
        let pair = try await SyncEnrollmentPair()
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        pair.member.identity.messageSigningError = .authenticationFailed
        await XCTAssertThrowsAsync(try await pair.member.poll(), DeviceIdentityError.authenticationFailed)
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .showingLink(pair.link), "nothing is frozen")
        pair.member.identity.messageSigningError = nil
        try await pair.member.poll()
        try await pair.joiner.poll()
        try await pair.member.poll()
        guard case .enteringJoinerCode = await pair.member.syncPhase() else { return XCTFail("the session goes on") }
    }

    func testACallForOneAttemptLeavesTheNextAlone() async throws {
        let harness = DeviceHarness(), member = try harness.makeDevice(.macOS), old = UUID(), new = UUID()
        _ = try await start(member, old)
        let link = try await start(member, new), messenger = member.messenger
        await XCTAssertThrowsAsync(try await messenger.enterSyncEnrollmentCode("123456", attempt: old),
                                   DeviceMessengerError.notAwaitingConfirmation)
        await XCTAssertThrowsAsync(try await messenger.confirmSyncEnrollment(approvalReason: "Join", attempt: old),
                                   DeviceMessengerError.notAwaitingConfirmation)
        await messenger.cancelSyncEnrollment(attempt: old)
        await XCTAssertNilAsync(await messenger.syncEnrollmentPhase(of: old))
        await XCTAssertEqualAsync(await messenger.syncEnrollmentPhase(of: new), .showingLink(link))
        await messenger.cancelSyncEnrollment(attempt: new)
        await XCTAssertEqualAsync(await messenger.syncEnrollmentPhase(of: new), .ended(.cancelled))
    }

    /// Two starts wait while the enrollment before them ends. The one that was called last gets the place, whichever of them
    /// comes back first, and the other leaves it alone.
    func testOfTwoStartsTheNewestGoesOn() async throws {
        for joins in [false, true] {
            for isFirstBackFirst in [false, true] {
                let pair = try await SyncEnrollmentPair(), harness = pair.harness, name = "joins: \(joins), \(isFirstBackFirst)"
                _ = try await pair.exchangeToCodes()
                let mac = joins ? pair.joiner : pair.member, messenger = mac.messenger, old = UUID(), new = UUID()
                let other = try await SyncEnrollmentPair(harness).link.text
                // Each start tells the other Mac that the open one is cancelled, and waits there.
                let waits = [Wait(), Wait()], next = Counter()
                harness.transport.beforeSubmission = { envelope in
                    guard envelope.sender == mac.id.text, let wait = next.take(from: waits) else { return }
                    await wait.entered.open()
                    await wait.goOn.wait()
                }
                @Sendable func start(_ attempt: UUID) async throws {
                    if joins {
                        try await messenger.joinSyncEnrollment(linkText: other, displayName: "Desk Mac", attempt: attempt)
                    } else {
                        _ = try await messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Studio Mac", attempt: attempt)
                    }
                }
                let first = Task { try await start(old) }
                await waits[0].entered.wait()
                let second = Task { try await start(new) }
                await waits[1].entered.wait()
                if isFirstBackFirst {
                    await waits[0].goOn.open()
                    await XCTAssertThrowsAsync(try await first.value, DeviceMessengerError.sessionEnded, name)
                    await waits[1].goOn.open()
                    try await second.value
                } else {
                    await waits[1].goOn.open()
                    try await second.value
                    await waits[0].goOn.open()
                    await XCTAssertThrowsAsync(try await first.value, DeviceMessengerError.sessionEnded, name)
                }
                await XCTAssertNilAsync(await messenger.syncEnrollmentPhase(of: old), name)
                switch await messenger.syncEnrollmentPhase(of: new) {
                case .showingLink?: XCTAssertFalse(joins, name)
                case .waitingForChallenge?: XCTAssertTrue(joins, name)
                case let phase: XCTFail("\(String(describing: phase)): \(name)")
                }
            }
        }
    }

    /// The person types a code while something of the session is still being sent. By the time that returns, another session
    /// has come as far, and the code was not meant for it.
    func testACodeEnteredBeforeAnotherSessionBeganIsNotCheckedAgainstThatOne() async throws {
        let pair = try await SyncEnrollmentPair(), harness = pair.harness, member = pair.member
        harness.transport.failNextSends(with: [.serviceUnavailable])
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        await pair.joiner.messenger.advanceSyncEnrollmentTimers()
        harness.transport.failNextSends(with: [.serviceUnavailable])
        try await member.poll()
        // The challenge is still queued, so the next call sends it first.
        let entered = AsyncGate(), goOn = AsyncGate()
        harness.transport.beforeSubmission = { envelope in
            guard envelope.kind == Int64(MessageKind.pairingChallenge.rawValue), envelope.sender == member.id.text else { return }
            await entered.open()
            await goOn.wait()
        }
        let typing = Task { try await member.messenger.enterSyncEnrollmentCode("123456") }
        await entered.wait()
        harness.transport.beforeSubmission = nil
        let next = try await SyncEnrollmentPair(harness, member: member)
        _ = try await next.exchangeToCodes()
        await goOn.open()
        do {
            try await typing.value
            XCTFail("nobody typed a code for the session that is open now")
        } catch { XCTAssertEqual(error as? DeviceMessengerError, .notAwaitingConfirmation) }
        guard case .enteringJoinerCode(_, attemptsRemaining: 3) = await member.syncPhase() else {
            return XCTFail("it counts for nothing there")
        }
    }

    /// The consent names one Mac in one session.
    func testAConsentHoldsForOneSessionOnly() async throws {
        let pair = try await SyncEnrollmentPair(), messenger = pair.member.messenger
        await XCTAssertNilAsync(await messenger.syncEnrollmentJoiner)
        let code = try await pair.exchangeToCodes()
        await XCTAssertNilAsync(await messenger.syncEnrollmentJoiner, "nobody is asked before code 1 matched")
        try await messenger.enterSyncEnrollmentCode(code.formatted)
        let joiner = try await XCTUnwrapAsync(await messenger.syncEnrollmentJoiner)
        XCTAssertEqual(joiner.card, pair.joiner.card)
        XCTAssertEqual(joiner.displayName, "Desk Mac")

        let next = try await SyncEnrollmentPair(pair.harness, member: pair.member)
        try await messenger.enterSyncEnrollmentCode(try await next.exchangeToCodes().formatted)
        await XCTAssertThrowsAsync(try await messenger.acceptSyncEnrollmentConsent(toAdd: joiner),
                                   DeviceMessengerError.notAwaitingConfirmation)
        guard case .consent = await pair.member.syncPhase() else { return XCTFail("still to be asked for") }
        try await pair.member.consent()
        guard case .showingMemberCode = await pair.member.syncPhase() else { return XCTFail("code 2 follows the consent") }
    }

    /// Until the result is stored, kind 3 stays in the inbox and the session has no result.
    func testTheResultIsStoredBeforeKind3IsProcessed() async throws {
        let stored = StoredResults()
        let pair = try await SyncEnrollmentPair { try stored.append($0) }
        stored.fails = true
        let code2 = try await pair.consentAndShowCode2(code1: try await pair.exchangeToCodes())
        try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        let sealed = try XCTUnwrap(joined.sealedConfirmation)
        try await pair.joiner.submit(sealed)
        for _ in 0..<4 {
            let report = try await pair.member.poll()
            XCTAssertEqual(report.outcomes[sealed.recordName], .failed)
        }
        XCTAssertTrue(pair.harness.transport.records(in: pair.member.id).contains(sealed), "however often it fails")
        guard case .showingMemberCode = await pair.member.syncPhase() else { return XCTFail("not confirmed yet") }
        XCTAssertEqual(stored.results, [])

        stored.fails = false
        let report = try await pair.member.poll()
        XCTAssertEqual(report.outcomes[sealed.recordName], .processed)
        await XCTAssertEqualAsync(await pair.member.syncResult(), stored.results.first)
        XCTAssertEqual(stored.results.map(\.confirmation), [joined.confirmation], "once")
        XCTAssertFalse(pair.harness.transport.records(in: pair.member.id).contains(sealed))
    }

    /// The session ends while the result is being stored. What is stored stays, and the message is done with. The App never ends
    /// its session from inside the callback: there the peer would still be told (`startSyncEnrollment`).
    func testASessionThatEndsWhileTheResultIsStored() async throws {
        let stored = StoredResults(), harness = DeviceHarness(), member = try harness.makeDevice(.macOS)
        let messenger = member.messenger
        let pair = try await SyncEnrollmentPair(harness, member: member) {
            try stored.append($0)
            await messenger.cancelSyncEnrollment()
        }
        let joined = try await pair.complete(confirms: false)
        XCTAssertEqual(stored.results.map(\.confirmation), [joined.confirmation])
        await XCTAssertEqualAsync(await member.syncPhase(), .ended(.cancelled))
        XCTAssertFalse(harness.transport.records(in: member.id).contains(try XCTUnwrap(joined.sealedConfirmation)))
    }

    /// Kind 3 was persisted for one account, so it goes to no other one, and under no permit that has ended.
    func testKind3IsSubmittedOnlyInItsOwnAccount() async throws {
        let access = DeviceUpgradeAccess()
        XCTAssertThrowsError(try access.permit(boundTo: "synthetic"), "no account is verified")
        access.finishRecheck(access.beginRecheck(), account: "synthetic") { true }
        let permit = try access.permit(boundTo: "synthetic")
        XCTAssertTrue(permit.isValid)
        XCTAssertThrowsError(try access.permit(boundTo: "another"))
        access.finishRecheck(access.beginRecheck(), account: "another") { true }
        XCTAssertFalse(permit.isValid)
        XCTAssertThrowsError(try access.permit(boundTo: "synthetic"))

        let pair = try await SyncEnrollmentPair(), joiner = pair.joiner.messenger, own = joiner.upgradeAccess
        own.finishRecheck(own.beginRecheck(), account: "synthetic") { true }
        let code2 = try await pair.consentAndShowCode2(code1: try await pair.exchangeToCodes())
        try await joiner.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await joiner.confirmSyncEnrollment(approvalReason: "Join"), sealed = try XCTUnwrap(joined.sealedConfirmation)
        func submissions() -> Int { pair.harness.transport.sentEnvelopes.count { $0 == sealed } }
        await XCTAssertThrowsAsync(try await joiner.submitSyncEnrollmentConfirmation(sealed, permit: access.permit(boundTo: "another")),
                                   DeviceMessengerError.sessionEnded, "another gate's permit")
        let before = try own.permit(boundTo: "synthetic")
        own.finishRecheck(own.beginRecheck(), account: "another") { true }
        await XCTAssertThrowsAsync(try await joiner.submitSyncEnrollmentConfirmation(sealed, permit: before),
                                   DeviceMessageRefusal.bindingMismatch, "the account has changed since")
        XCTAssertThrowsError(try own.permit(boundTo: "synthetic"))
        XCTAssertEqual(submissions(), 0)
        own.finishRecheck(own.beginRecheck(), account: "synthetic") { true }
        try await joiner.submitSyncEnrollmentConfirmation(sealed, permit: own.permit(boundTo: "synthetic"))
        XCTAssertEqual(submissions(), 1)
    }

    /// The member starts no Add from an hour before the time at which the joining Mac gives up.
    func testTheLastHourBeginsAnHourBeforeTheDeadline() {
        let qrExpiry = Date(timeIntervalSince1970: 1_800_000_000), deadline = SyncEnrollmentDerivation.deadline(qrExpiry: qrExpiry)
        XCTAssertEqual(deadline.timeIntervalSince(qrExpiry), 24 * 60 * 60)
        XCTAssertEqual(SyncEnrollmentDerivation.lastHour(before: deadline).timeIntervalSince(qrExpiry), 23 * 60 * 60)
    }
}

/// What the member's App has stored.
private final class StoredResults: @unchecked Sendable {
    struct Refused: Error {}

    private let lock = NSLock()
    private var stored: [SyncEnrollmentResult] = []
    private var refuses = false
    var results: [SyncEnrollmentResult] { lock.withLock { stored } }
    var fails: Bool {
        get { lock.withLock { refuses } }
        set { lock.withLock { refuses = newValue } }
    }

    func append(_ result: SyncEnrollmentResult) throws {
        try lock.withLock {
            if refuses { throw Refused() }
            stored.append(result)
        }
    }
}

/// A call that is held: `entered` once it is there, until `goOn`.
private struct Wait {
    let entered = AsyncGate(), goOn = AsyncGate()
}

/// Hands out one after another, and then nil.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func take<T>(from values: [T]) -> T? {
        lock.withLock {
            defer { count += 1 }
            return count < values.count ? values[count] : nil
        }
    }
}

/// Lets everyone through once it is open.
private actor AsyncGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
}
