import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Creating, replacing and removing the recovery key (credential-sync spec → Recovery key, rotation and restore): what the
/// person sees, and what a stop, a lost answer and a wait leave. Two and three Macs with real libraries over one in-memory
/// server, and one check after each (`assertRecovery`). What two Macs do to each other's key is in
/// `SyncRecoveryKeyFlowTests+Macs.swift`, the envelopes in `SyncRecoveryEnvelopeTests.swift`. Synthetic values only.
final class SyncRecoveryKeyFlowTests: SyncRecoveryTestCase {
    static let one = "SYNTHETIC-ONE"

    // MARK: The life of a key

    /// It is shown once its statement is on the chain, until its last group is typed, and counts as unsaved until then.
    func testANewKeyIsShownUntilItIsConfirmed() async throws {
        let macs = try await library("A", "B"), a = macs[0], person = person(a)
        try a.create(Self.one)
        var key = try await a.status.recoveryKey
        XCTAssertNil(key)
        let flow = try person.begin(person.creation)
        XCTAssertEqual(flow.phase, .ready)
        XCTAssertNil(flow.recoveryKey)
        person.whileAsked = {
            XCTAssertEqual(flow.phase, .working)
            XCTAssertNil(flow.recoveryKey, "nothing is on the chain yet")
        }
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing)
        XCTAssertEqual(flow.recoveryKey, written)
        XCTAssertEqual(person.reasons, ["create a recovery key"])
        XCTAssertEqual(a.identity.approvals, 3, "the Found, B's Add and this one")
        let set = try await a.pass.chain.tip
        key = try await a.status.recoveryKey
        XCTAssertEqual(key, .init(statement: set.digest, setter: try a.admission, setAt: a.clock.now(), isInCloud: true, isUnsaved: true))
        XCTAssertEqual(set.kind, .recovery)
        XCTAssertNil(set.body.newEpoch)

        let activity = person.activity
        flow.copyRecoveryKey()
        XCTAssertEqual(person.copied, [try XCTUnwrap(written)])
        flow.noteActivity()
        XCTAssertEqual(person.activity, activity + 2)
        // No key has a U.
        for wrong in ["", "UUUU", String(try XCTUnwrap(written).suffix(3))] {
            flow.confirmation = wrong
            XCTAssertFalse(flow.isConfirmed)
            await flow.confirm()
            XCTAssertEqual(flow.phase, .showing)
        }
        XCTAssertTrue(try a.stateKeys.contains(.pendingRecoveryKey))
        flow.confirmation = try XCTUnwrap(written).suffix(4).lowercased()
        XCTAssertTrue(flow.isConfirmed)
        await flow.confirm()
        XCTAssertEqual(flow.phase, .ended(.done))
        XCTAssertNil(flow.recoveryKey)
        XCTAssertEqual(flow.confirmation, "")
        XCTAssertFalse(try a.stateKeys.contains(.pendingRecoveryKey))
        let isUnsaved = try await person.key().isUnsaved
        XCTAssertFalse(isUnsaved)
        try await assertRecovery(macs)
        // Only the Mac that set it could have said so.
        let elsewhere = try await self.person(macs[1]).key()
        XCTAssertEqual(elsewhere.setter, try a.admission)
        XCTAssertFalse(elsewhere.isUnsaved)
    }

    /// The key that was written down opens the zone whatever came after it, and one that was replaced opens nothing.
    func testAKeyOpensWhatCameAfterIt() async throws {
        let macs = try await library("A", "B", "C", "D"), a = macs[0], b = macs[1], left = [a, b]
        try a.create(Self.one)
        try await assertSame(macs)
        try await person(a).carryOut(person(a).creation)
        try await assertRecovery(macs, "Create")
        var sealed = envelopes
        func assertAnew(_ message: String, line: UInt = #line) {
            XCTAssertEqual(envelopes.count, 1, message, line: line)
            XCTAssertNotEqual(envelopes, sealed, message, line: line)
            sealed = envelopes
        }
        try b.change(Self.one, to: "synthetic-second")
        try await assertRecovery(macs, "an edit")
        XCTAssertEqual(envelopes, sealed)
        try await macs[3].leave()
        try await assertRecovery([a, b, macs[2]], "a Leave and its Rotate")
        assertAnew("a Leave and its Rotate")
        try await remove(macs[2], by: b)
        try await assertRecovery(left, "a Remove")
        assertAnew("a Remove")

        let first = try XCTUnwrap(written)
        try await person(b).carryOut(person(b).replacement)
        XCTAssertEqual(person(b).reasons, ["replace the recovery key"])
        try await assertRecovery(left, "a Replace")
        assertAnew("a Replace")
        XCTAssertNotEqual(written, first)
        XCTAssertNil(try opened(by: first), "the old key")
        try a.change(Self.one, to: "synthetic-third")
        try await assertRecovery(left, "another edit")

        try await person(a).carryOut(person(a).removal)
        XCTAssertEqual(person(a).reasons.last, "remove the recovery key")
        try await assertRecovery(left, "a removal")
        XCTAssertEqual(envelopes, [])
        for mac in left {
            let key = try await mac.status.recoveryKey
            XCTAssertNil(key)
            XCTAssertNil(try mac.keptEnvelope)
        }
        try await person(b).carryOut(person(b).creation)
        try await assertRecovery(left, "another one")
        let epoch = try await a.pass.chain.state.newestEpoch
        XCTAssertEqual(epoch, 5, "a new one for each but the two that created a key")
    }

    /// What holds the secret shows nothing of it, however it is printed.
    func testPrintingANewKeyShowsNothing() async throws {
        let macs = try await library("A"), new = try macs[0].vault.makeSyncRecoveryKey(), text = new.text.groupedText
        XCTAssertEqual(try BackupRecoveryKey(parsing: text).syncKey(for: Mac.libraryID).publicKeys, new.key.publicKeys)
        var dumped = ""
        dump(new, to: &dumped)
        dump(new.key, to: &dumped)
        let printed = [dumped, "\(new)", String(reflecting: new), "\(new.key)", String(reflecting: new.key)]
        for text in printed {
            XCTAssertTrue(text.contains("redacted"), text)
            for part in new.text.groupedText.split(separator: "-") { XCTAssertFalse(text.contains(part)) }
            XCTAssertFalse(text.contains("latticeSeed"), text)
        }
        let binding = try XCTUnwrap(macs[0].vault.syncBinding()?.id)
        macs[0].vault.endManagementSession()
        XCTAssertThrowsError(try macs[0].vault.makeSyncRecoveryKey())
        XCTAssertThrowsError(try macs[0].vault.confirmSyncRecoveryKey(Mac.digest("key"), binding: binding))
    }

    // MARK: Stops

    private func beginning(replacing: Bool) async throws -> (macs: [Mac], change: SyncRecoveryKeyChange) {
        try await startOver()
        let macs = try await library("A", "B"), person = person(macs[0])
        try macs[0].create(Self.one)
        if replacing { try await person.carryOut(person.creation) }
        try await assertSame(macs)
        return (macs, replacing ? try await person.replacement : person.creation)
    }

    /// The App stops after each commit of the flow in turn, or without having reached CloudKit. After a relaunch it says
    /// "unsaved" exactly when the key on the chain is new and was not confirmed.
    private func endAfterCommits(replacing: Bool) async throws {
        let undisturbed = try await beginning(replacing: replacing), counting = SyncCommitObserver()
        try undisturbed.macs[0].observe(counting)
        try await person(undisturbed.macs[0]).carryOut(undisturbed.change)
        try undisturbed.macs[0].stopObserving(counting)
        try await assertRecovery(undisturbed.macs, "undisturbed")
        var seen = Set<String>()
        for last in Array(0...counting.count) + [.max] {
            let (macs, change) = try await beginning(replacing: replacing), a = macs[0], person = person(a), what = "after \(last) commits"
            let old = try await a.status.recoveryKey?.statement, observer = SyncCommitObserver(allowing: last)
            if last == .max { a.transport.failNext(.send, with: .networkUnavailable) }
            try a.observe(observer)
            let flow = try person.begin(change)
            await person.proceed(flow)
            let isShown = flow.phase == .showing
            await person.confirm(flow)
            let isConfirmed = flow.phase == .ended(.done)
            try a.stopObserving(observer)
            // It was the issuer's to keep, whether or not a fetch ever brings it.
            server.withhold(from: a.name) { $0.hasPrefix("r_") }
            try await person.relaunch()
            try await a.coordinator.refresh()
            let current = try await a.pass.chain.currentRecoveryEnvelope
            XCTAssertEqual(try a.keptEnvelope.map { try SyncEnvelope(bytes: $0).digest }, current, what)
            server.release(to: a.name)
            let key = try await a.status.recoveryKey, isNew = key != nil && key?.statement != old
            XCTAssertEqual(key?.isUnsaved ?? false, isNew && !isConfirmed, what)
            XCTAssertTrue(isNew || !isShown, what)
            seen.insert("\(isNew) \(isShown) \(isConfirmed)")
            try await assertRecovery(macs, what)
            if key == nil {
                try await person.carryOut(person.creation)
            } else if key?.isUnsaved == true {
                try await person.carryOut(person.replacement)
            }
            try await assertRecovery(macs, what)
            let isUnsaved = try await person.key().isUnsaved
            XCTAssertFalse(isUnsaved, what)
        }
        XCTAssertEqual(seen, ["false false false", "true false false", "true true false", "true true true"])
    }

    func testAStopBetweenAnyTwoStepsOfACreate() async throws { try await endAfterCommits(replacing: false) }
    func testAStopBetweenAnyTwoStepsOfAReplace() async throws { try await endAfterCommits(replacing: true) }

    // MARK: Lost answers and waits

    /// The answer is lost, with the statement saved or not, and the tip may move before the person tries again. No other
    /// authentication is asked for, and what is on the chain is signed only once.
    func testAnotherTryAfterALostAnswer() async throws {
        for omitsOwn in [false, true] {
            for (isSaved, moves) in [(true, false), (true, true), (false, false), (false, true)] {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], what = "omits \(omitsOwn), saved \(isSaved), moves \(moves)"
                a.leavesOutOwnSaves = omitsOwn
                let person = person(a), signed = a.identity.approvals, flow = try person.begin(person.creation)
                a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
                await person.proceed(flow)
                XCTAssertEqual(flow.phase, .unfinished, what)
                XCTAssertEqual(flow.failure as? SyncTransportError, .timedOut, what)
                XCTAssertNil(flow.recoveryKey, what)
                if moves { try await macs[1].rotate() }
                person.answer = .cancelled
                await person.proceed(flow)
                XCTAssertEqual(flow.phase, .showing, what)
                XCTAssertNil(flow.failure, what)
                XCTAssertEqual(person.reasons.count, 1, what)
                XCTAssertEqual(a.identity.approvals, signed + (moves && !isSaved ? 2 : 1), what)
                await person.confirm(flow)
                try await assertRecovery(macs, what)
            }
        }
    }

    /// The flow ends before another try. The key is gone, so the statement is not sent any more, and every complete read asks
    /// for it. It counts once it is there, also when it arrives late, and its key is unsaved.
    func testAStatementWhoseFlowEnded() async throws {
        for omitsOwn in [false, true] {
            for isSaved in [true, false] {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], person = person(a), what = "omits \(omitsOwn), saved \(isSaved)"
                a.leavesOutOwnSaves = omitsOwn
                let log = try await a.logged(), flow = try person.begin(person.creation)
                a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
                await person.proceed(flow)
                flow.end()
                XCTAssertEqual(flow.phase, .ended(.closed))
                let stored = try SyncStatement(bytes: XCTUnwrap(a.stored)), batch = try XCTUnwrap(log.batches.last)
                log.clear()
                if !isSaved {
                    for _ in 0..<2 {
                        try await assertRecovery(macs, what)
                        try await person.relaunch()
                    }
                    let key = try await a.status.recoveryKey
                    XCTAssertNil(key, what)
                    XCTAssertEqual(log.reads.count { $0 == stored.recordName }, 6, what)
                    XCTAssertFalse(log.batches.contains { $0.saves.contains { $0.name == stored.recordName } }, what)
                    XCTAssertEqual(try a.stored, stored.bytes, what)
                    try await a.arrive(batch)
                }
                try await assertRecovery(macs, what)
                XCTAssertNil(try a.stored, what)
                let key = try await person.key()
                XCTAssertEqual(key.statement, stored.digest, what)
                XCTAssertTrue(key.isUnsaved, what)
                XCTAssertNil(written)
                try await person.carryOut(person.replacement)
                try await assertRecovery(macs, what)
            }
        }
    }

    /// A statement whose flow has ended goes once another one took its place: it never fits again. While the flow is open it
    /// stays for another try.
    func testAnOvertakenStatementGoesWithItsFlow() async throws {
        for removes in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], person = person(a)
            if removes { try await person.carryOut(person.creation) }
            let log = try await a.logged(), flow = try person.begin(removes ? person.removal(of: macs[2]) : person.creation)
            a.transport.failNext(.send, with: .timedOut)
            await person.proceed(flow)
            let stored = try SyncStatement(bytes: XCTUnwrap(a.stored))
            try await macs[1].rotate()
            try await a.coordinator.refresh()
            XCTAssertEqual(try a.stored, stored.bytes, "removes \(removes)")
            flow.end()
            try await a.coordinator.refresh()
            XCTAssertNil(try a.stored, "removes \(removes)")
            log.clear()
            try await a.coordinator.refresh()
            XCTAssertEqual(log.reads, [])
            // A request that CloudKit still had could set the key all the same.
            XCTAssertTrue(try a.stateKeys.contains(.pendingRecoveryKey))
            let isUnsaved = try await a.status.recoveryKey?.isUnsaved
            XCTAssertEqual(isUnsaved, removes ? false : nil)
            try await assertRecovery(macs)
        }
    }

    /// The first statement is let go of for the next one, and arrives after that. The Mac's own fetches may leave it out, and
    /// the tip names it. Two after the same one would be a fork that no other Mac has a part in.
    func testAStatementThatArrivesAfterItWasLetGo() async throws {
        for omitsOwn in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], person = person(a), log = try await a.logged()
            a.leavesOutOwnSaves = omitsOwn
            let first = try person.begin(person.creation)
            a.transport.failNext(.send, with: .timedOut)
            await person.proceed(first)
            first.end()
            let late = try SyncStatement(bytes: XCTUnwrap(a.stored)), batch = try XCTUnwrap(log.batches.last)
            let second = try person.begin(person.creation)
            a.transport.failNext(.send, with: .timedOut)
            await person.proceed(second)
            XCTAssertNotEqual(try a.stored, late.bytes)
            try await a.arrive(batch)
            await person.proceed(second)
            XCTAssertEqual(second.phase, .ended(.noLongerApplies), "omits \(omitsOwn)")
            XCTAssertEqual(server.records(in: Mac.libraryID).count { $0.name.hasPrefix("s_") }, 3, "omits \(omitsOwn)")
            for mac in macs {
                try await mac.sync()
                let forks = try await mac.coordinator.openForks
                XCTAssertEqual(forks.count, 0, "omits \(omitsOwn)")
            }
            let key = try await person.key()
            XCTAssertEqual(key.statement, late.digest)
            XCTAssertTrue(key.isUnsaved)
            XCTAssertNil(written)
            try await person.carryOut(person.replacement)
            try await assertRecovery(macs)
        }
    }

    /// Offline, and while CloudKit asks for a wait, the key and its consent stay, and one authentication is enough.
    func testCreateOfflineAndDuringAWait() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), person = person(a)
        let flow = try person.begin(person.creation)
        func assertWaits(_ error: SyncTransportError, _ message: String, line: UInt = #line) async {
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .unfinished, message, line: line)
            XCTAssertEqual(flow.failure as? SyncTransportError, error, message, line: line)
        }
        a.transport.failNext(.fetch, with: .networkUnavailable)
        await assertWaits(.networkUnavailable, "offline")
        let fetches = log.fetchCount
        await assertWaits(.networkUnavailable, "at once")
        XCTAssertEqual(log.fetchCount, fetches, "it says so without a call")
        a.clock.advance(by: SyncTransportWait.standard)
        a.transport.failNext(.send, with: .rateLimited(retryAfter: 120))
        await assertWaits(.rateLimited(retryAfter: 120), "a wait")
        XCTAssertNotNil(try a.stored)
        a.clock.advance(by: 60)
        await assertWaits(.rateLimited(retryAfter: 120), "within the wait")
        a.clock.advance(by: 60)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing)
        XCTAssertEqual(person.reasons.count, 1)
        await person.confirm(flow)
        try await assertRecovery(macs)
    }

    // MARK: Authentication and session

    /// Nothing is stored, and only another authentication sets a key.
    func testWithoutAnAuthenticationNothingIsSet() async throws {
        let macs = try await library("A", "B"), a = macs[0], person = person(a), signed = a.identity.approvals
        person.answer = .cancelled
        let cancelled = try person.begin(person.creation)
        await person.proceed(cancelled)
        XCTAssertEqual(cancelled.phase, .ended(.cancelled))
        let flow = try person.begin(person.creation)
        person.answer = .failed
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .ready)
        XCTAssertEqual(flow.failure as? DeviceIdentityError, .authenticationFailed)
        XCTAssertNil(try a.stored)
        XCTAssertFalse(try a.stateKeys.contains(.pendingRecoveryKey))
        XCTAssertEqual(a.identity.approvals, signed)
        person.answer = .authenticated(.allow)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing)
        XCTAssertEqual(person.reasons.count, 3)
        await person.confirm(flow)
        try await assertRecovery(macs)
    }

    /// The flow is closed while the system asks, or the session ends there: nothing is stored.
    func testAFlowThatEndsWhileTheSystemAsks() async throws {
        let macs = try await library("A", "B"), a = macs[0], person = person(a), signed = a.identity.approvals
        for endsSession in [false, true] {
            let flow = try person.begin(person.creation)
            person.whileAsked = { if endsSession { a.vault.endManagementSession() } else { flow.end() } }
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, endsSession ? .ready : .ended(.closed))
            XCTAssertNil(try a.stored)
            XCTAssertEqual(a.identity.approvals, signed)
            flow.end()
        }
        // Without a session it does not even ask.
        let count = person.reasons.count, flow = try person.begin(person.creation)
        await person.proceed(flow)
        XCTAssertEqual(person.reasons.count, count)
        XCTAssertNotNil(flow.failure)
        flow.end()
        try a.vault.beginManagementSession(using: .accepted)
        try await assertRecovery(macs)
    }

    /// The management session ends while the key is on its way, and while it is shown. It is not shown any more, also when the
    /// person is back, and is unsaved.
    func testTheKeyGoesWithItsSession() async throws {
        for (isShown, tellsTheFlow) in [(false, false), (false, true), (true, false), (true, true)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], person = person(a), flow = try person.begin(person.creation)
            let what = "shown \(isShown), told \(tellsTheFlow)"
            func endSession() {
                a.vault.endManagementSession()
                if tellsTheFlow { person.flows.managementSessionEnded() }
            }
            if isShown {
                await person.proceed(flow)
                endSession()
            } else {
                let hold = a.transport.holdNext(.send, at: .reply), task = Task { await person.proceed(flow) }
                await hold.reached()
                endSession()
                await hold.release()
                await task.value
                XCTAssertNil(written, what)
                XCTAssertEqual(flow.phase, .ended(.closed), what)
            }
            try a.vault.beginManagementSession(using: .accepted)
            XCTAssertNil(flow.recoveryKey, what)
            await person.confirm(flow)
            XCTAssertEqual(flow.phase, .ended(.closed), what)
            try await assertRecovery(macs, what)
            let isUnsaved = try await person.key().isUnsaved
            XCTAssertTrue(isUnsaved, what)
            try await person.carryOut(person.replacement)
            try await assertRecovery(macs, what)
        }
    }

    /// The management window of the App asks as it does for a backup.
    func testTheWindowOfTheApp() async throws {
        let fixture = try BackupFlowFixture()
        defer { fixture.tearDown() }
        try fixture.openManagement(in: fixture.target)
        let window = SyncRecoveryKeyFlows.Window(fixture.viewModel), reason = ManagementAuthenticationAction.createRecoveryKey.reasonKey
        guard case .authenticated = await window.authenticate(reason, []) else { return XCTFail("refused") }
        fixture.prompts.result = .cancelled
        guard case .cancelled = await window.authenticate(reason, []) else { return XCTFail("not cancelled") }
        XCTAssertEqual(fixture.prompts.reasons, [reason, reason])
        window.noteActivity()
        XCTAssertTrue(fixture.viewModel.hasManagementSession)
    }

    /// The App opens one at a time, of whatever kind.
    func testOneFlowIsOpenAtATime() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), flow = try person.begin(person.creation)
        for change in [person.creation, try person.removal(of: macs[2])] { XCTAssertNil(person.flows.begin(change)) }
        XCTAssertIdentical(person.flows.open, flow)
        await person.proceed(flow)
        XCTAssertNil(person.flows.begin(try person.removal(of: macs[2])), "one that shows its key")
        await person.confirm(flow)
        XCTAssertNil(person.flows.open)
        try await person.carryOut(person.removal(of: macs[2]))
        try await assertRecovery([a, macs[1]])
    }

    /// Whatever ends a flow, nobody keeps it, and its key goes with it.
    func testAFlowThatHasEndedIsLetGo() async throws {
        let macs = try await library("A"), person = person(macs[0])
        weak var ended: SyncRecoveryKeyFlow?, flows: SyncRecoveryKeyFlows?
        for confirms in [true, false] {
            let change = confirms ? person.creation : try await person.replacement
            do {
                let flow = try person.begin(change)
                ended = flow
                await person.proceed(flow)
                XCTAssertEqual(flow.phase, .showing)
                if confirms { await person.confirm(flow) } else { flow.end() }
            }
            XCTAssertNil(ended, "confirms \(confirms)")
        }
        flows = person.flows
        person.openApp()
        XCTAssertNil(flows)
    }
}
