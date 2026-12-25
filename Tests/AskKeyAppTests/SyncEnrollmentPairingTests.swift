import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// One pairing session as the App drives it on both sides, before anything of the library changes: when it begins, what ends
/// it, and that nothing of an ended one reaches the next (credential-sync spec → Enrollment pairing). Synthetic values only.
final class SyncEnrollmentPairingTests: SyncEnrollmentTestCase {
    func testBothSidesUpToTheResult() async throws {
        let a = try await idle("A"), b = try await idle("B")
        var stored: [SyncEnrollmentResult] = [], ends = 0
        let enrollment = try await SyncTestEnrollment(a, b) { stored.append($0) }
        enrollment.memberSide.onEnd = { ends += 1 }
        XCTAssertEqual(enrollment.memberSide.phase, .showingLink(enrollment.link))
        XCTAssertEqual(enrollment.joinerSide.phase, .waitingForChallenge)
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
        let joined = try await enrollment.confirm()
        XCTAssertEqual(stored, [])
        await enrollment.memberSide.tick()
        XCTAssertEqual(stored.map(\.transcript), [joined.transcript])
        XCTAssertEqual(stored.first?.joinerDisplayName, "B")
        XCTAssertEqual(stored.first?.deadline, joined.deadline)
        guard case .confirmed = enrollment.memberSide.phase else { return XCTFail("the member has verified kind 3") }
        XCTAssertTrue(enrollment.memberSide.isOpen, "until its flow has taken over")
        enrollment.memberSide.finish()
        XCTAssertEqual(ends, 1)
        await assertItIsOver(enrollment.memberSide, nil, on: a)
        await assertItIsOver(enrollment.joinerSide, nil, on: b)
        XCTAssertEqual(sent(.pairingCancellation), 0)
        // Pairing alone writes nothing of sync, and asks CloudKit for nothing of it.
        for services in [a, b] {
            XCTAssertEqual(try services.mac.rows().filter { $0.hasPrefix("sync_") }, [])
            XCTAssertEqual(services.log.events, [])
        }
    }

    /// `onEnd` tells the flow, whatever ended the session, and the other Mac is told before kind 3.
    func testWhatEndsASession() async throws {
        let ends: [(String, tellsTheOther: Bool, PairingEndReason, (SyncServicesMac, SyncEnrollmentPairing) async throws -> Void)] = [
            ("the person cancels", true, .cancelled, { _, side in await side.cancel() }),
            ("the management session ends", true, .cancelled, { a, side in
                a.script.managementActive = false
                await a.devices.managementSessionEnded()
                try await self.until("it ends") { !side.isOpen }
            }),
            ("the management session has ended unnoticed", true, .cancelled, { a, side in
                a.script.managementActive = false
                await side.tick()
            }),
            ("the device services close", false, .cancelled, { a, _ in a.devices.stopServices() }),
            ("the account may have changed", false, .cancelled, { a, _ in await a.devices.accountMayHaveChanged() }),
            ("the gate closes unnoticed", false, .cancelled, { a, side in
                a.mac.reopenGate()
                await side.tick()
            }),
            ("its time is over, and nothing can be fetched", false, .expired, { a, side in
                a.mac.backend.transport.failNextZoneFetches(with: [.networkUnavailable])
                a.mac.clock.advance(by: 21 * 60)
                await side.tick()
            }),
        ]
        for (name, tellsTheOther, reason, end) in ends {
            let a = try await idle("A"), b = try await idle("B")
            let enrollment = try await SyncTestEnrollment(a, b), side = enrollment.memberSide
            var ended: [SyncEnrollmentPhase?] = []
            side.onEnd = { ended.append(side.phase) }
            _ = try await enrollment.exchangeToCodes()
            let messenger = try XCTUnwrap(a.devices.services?.messenger)
            try await end(a, side)
            XCTAssertEqual(ended, [.ended(reason)], name)
            await assertItIsOver(enrollment.memberSide, reason, on: a, name, heldElsewhere: true)
            await side.cancel()
            await side.tick()
            XCTAssertEqual(ended.count, 1, "once: \(name)")
            let phase = await messenger.syncEnrollmentPhase
            XCTAssertEqual(phase, .ended(reason), "the messenger's session too: \(name)")
            try await until("what was cancelled is sent: \(name)") { self.sent(.pairingCancellation) == (tellsTheOther ? 1 : 0) }
            await enrollment.joinerSide.tick()
            XCTAssertEqual(enrollment.joinerSide.isOpen, !tellsTheOther, name)
            if tellsTheOther { XCTAssertEqual(enrollment.joinerSide.phase, .ended(.cancelledByPeer), name) }
            await enrollment.joinerSide.cancel()
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name)
            try await closeServices()
            try await startOver()
        }
    }

    /// Whatever keeps an enrollment from beginning says so, and none of it is in the way later.
    func testWhatKeepsAnEnrollmentFromBeginning() async throws {
        let a = try await idle("A"), devices = a.devices!, vault = a.mac.vault
        a.script.managementActive = false
        await assertRefused(.devices(.managementRequired)) { try devices.beginSyncPairing() }
        a.script.managementActive = true
        let open = try devices.beginSyncPairing()
        await assertRefused(.enrollmentOpen, "one is open") { try devices.beginSyncPairing() }
        await open.cancel()

        // A founding or a join that has not finished.
        _ = try vault.beginSyncBinding(libraryID: Mac.libraryID, userRecordName: Mac.account)
        await assertRefused(.unfinished) { try devices.beginSyncPairing() }
        try a.mac.becomeMember()
        try await devices.beginSyncPairing().cancel()
        // Another one that waits for its end, or that does not open.
        let stored = try await enrollment()
        try vault.beginSyncEnrollment(stored)
        await assertRefused(.enrollmentOpen, "one is stored") { try devices.beginSyncPairing() }
        try vault.store.writeSyncTables { try $0.setState(.enrollment, Data("synthetic".utf8)) }
        await assertRefused(.unreadable) { try devices.beginSyncPairing() }
        try vault.store.writeSyncTables { try $0.deleteState(.enrollment) }
        try await devices.beginSyncPairing().cancel()
        try vault.store.writeSyncTables { try $0.setState(.binding, Data("synthetic".utf8)) }
        await assertRefused(.unreadable) { try devices.beginSyncPairing() }
        try vault.store.writeSyncTables { try $0.deleteState(.binding) }
        try await devices.beginSyncPairing().cancel()
    }

    func testWhatIsMissingWhenItIsPrepared() async throws {
        let a = try await idle("A"), backend = a.mac.backend
        backend.inboxPreparationError = .networkUnavailable
        var pairing = try a.devices.beginSyncPairing()
        await assertRefused(.devices(.iCloudUnavailable)) { try await pairing.prepare() }
        await assertItIsOver(pairing, nil, on: a, "a failed step ends it")
        backend.inboxPreparationError = nil

        backend.accountState = .noAccount
        await a.devices.refreshAccount()
        pairing = try a.devices.beginSyncPairing()
        await assertRefused(.devices(.accountUnavailable(.noAccount))) { try await pairing.prepare() }
        await assertItIsOver(pairing, nil, on: a)
        backend.accountState = .available(userRecordName: Mac.account)
        pairing = try a.devices.beginSyncPairing()
        try await pairing.prepare()
        await pairing.cancel()

        // The gate closes before a session has begun.
        pairing = try a.devices.beginSyncPairing()
        a.devices.accountInvalidated()
        await assertItIsOver(pairing, nil, on: a)
        XCTAssertNil(pairing.phase)
    }

    /// The first thing a new Mac does with others may be to join a library.
    func testAMacWithoutAnIdentityGetsOne() async throws {
        let a = try await idle("A"), mac = try mac("B"), b = services(on: mac)
        await b.launch()
        XCTAssertFalse(b.devices.hasIdentity)
        mac.backend.isSecureEnclaveAvailable = false
        var pairing = try b.devices.beginSyncPairing()
        await assertRefused(.devices(.secureEnclaveUnavailable)) { try await pairing.prepare() }
        XCTAssertFalse(b.devices.hasIdentity)
        mac.backend.isSecureEnclaveAvailable = true
        await b.quit()
        await b.launch()

        let shown = try a.devices.beginSyncPairing()
        try await shown.prepare()
        let link = try await SyncTestEnrollment.show(shown, a)
        pairing = try b.devices.beginSyncPairing()
        try await pairing.prepare()
        XCTAssertTrue(b.devices.hasIdentity)
        try await SyncTestEnrollment.follow(link, pairing, b)
        await shown.tick()
        guard case .waitingForJoiner = shown.phase else { return XCTFail("the request has arrived") }
        await pairing.cancel()
        await shown.cancel()
    }

    /// Its codes go with it, also if what hears of its end holds it.
    func testNothingHoldsASessionThatHasEnded() async throws {
        let a = try await idle("A")
        for ends: @MainActor (SyncEnrollmentPairing) async -> Void in [{ await $0.cancel() }, { $0.finish() }] {
            var pairing: SyncEnrollmentPairing? = try a.devices.beginSyncPairing(), hasHeard = false
            pairing?.onEnd = { [pairing] in hasHeard = pairing != nil }
            weak var ended = pairing
            if let pairing { await ends(pairing) }
            pairing = nil
            XCTAssertTrue(hasHeard)
            try await until("it is gone") { ended == nil }
        }
    }

    /// The person closes the sheet while the account is asked for, before the new identity is stored.
    func testACancelWhileTheIdentityIsCreated() async throws {
        let mac = try mac("B"), b = services(on: mac), checking = SyncGate()
        await b.launch()
        mac.backend.accountAnswerGate = { await checking.pass() }
        let pairing = try b.devices.beginSyncPairing(), preparing = Task { try await pairing.prepare() }
        await checking.arrived()
        await pairing.cancel()
        mac.backend.accountAnswerGate = nil
        await checking.open()
        await assertThrows(DeviceMessengerError.sessionEnded) { try await preparing.value }
        await assertItIsOver(pairing, nil, on: b)
        XCTAssertFalse(b.devices.hasIdentity)
        let next = try b.devices.beginSyncPairing()
        try await next.prepare()
        XCTAssertTrue(b.devices.hasIdentity)
        await next.cancel()
    }

    /// The person closes the sheet while a step is out, and opens another. Nothing of the first one is in the second.
    func testACancelWhileAStepIsOut() async throws {
        let a = try await idle("A"), backend = a.mac.backend
        let checking = SyncGate()
        backend.accountState = .temporarilyUnavailable
        await a.devices.refreshAccount()
        backend.accountState = .available(userRecordName: Mac.account)
        backend.accountAnswerGate = { await checking.pass() }
        let first = try a.devices.beginSyncPairing()
        let preparing = Task { try await first.prepare() }
        await checking.arrived()
        await first.cancel()
        backend.accountAnswerGate = nil
        await checking.open()
        await assertThrows(DeviceMessengerError.sessionEnded) { try await preparing.value }
        await assertItIsOver(first, nil, on: a)
        XCTAssertNil(first.phase, "no session had begun")

        // Now while the link's card is being published.
        let publishing = SyncGate()
        a.devices.recheckAccountIfUnavailable()
        try await until("the account is there again") { a.devices.account == .available }
        let second = try a.devices.beginSyncPairing()
        try await second.prepare()
        inbox.beforeSubmission = { _ in await publishing.pass() }
        let starting = Task { try await SyncTestEnrollment.show(second, a) }
        await publishing.arrived()
        await second.cancel()
        inbox.beforeSubmission = nil
        let third = try a.devices.beginSyncPairing()
        try await third.prepare()
        let link = try await SyncTestEnrollment.show(third, a)
        await publishing.open()
        await assertThrows(DeviceMessengerError.sessionEnded) { try await starting.value }
        await third.tick()
        XCTAssertEqual(third.phase, .showingLink(link))
        XCTAssertNil(second.phase)
        await third.cancel()
    }

    /// The session ends while the member's flow stores the result.
    func testASessionThatEndsWhileAStepRuns() async throws {
        let a = try await idle("A"), b = try await idle("B"), enrollment = try await SyncTestEnrollment(a, b)
        let side = enrollment.memberSide
        await assertThrows(DeviceMessengerError.sessionEnded) {
            try await side.perform { _, _, _ in await side.cancel() }
        }
        await assertItIsOver(side, .cancelled, on: a, heldElsewhere: true)
        await enrollment.joinerSide.cancel()
    }

    func testTheThirdWrongCodeEndsIt() async throws {
        let a = try await idle("A"), b = try await idle("B"), enrollment = try await SyncTestEnrollment(a, b)
        let code = try await enrollment.exchangeToCodes(), wrong = code.formatted.contains("1") ? "000000" : "111111"
        for remaining in [2, 1] {
            await assertThrows(DeviceMessengerError.wrongCode(attemptsRemaining: remaining)) { try await enrollment.memberSide.enterCode(wrong) }
            guard case .enteringJoinerCode(_, remaining) = enrollment.memberSide.phase else { return XCTFail("the phase counts them") }
        }
        await assertThrows(DeviceMessengerError.wrongCode(attemptsRemaining: 0)) { try await enrollment.memberSide.enterCode(wrong) }
        await assertItIsOver(enrollment.memberSide, .codeMismatch, on: a, heldElsewhere: true)
        await enrollment.joinerSide.tick()
        XCTAssertFalse(enrollment.joinerSide.isOpen)
    }

    /// The App polls by itself while the session is open, and stops with it.
    func testTheInboxIsFetchedWhileTheSessionIsOpen() async throws {
        let a = try mac("A")
        try a.storeIdentity()
        let services = services(on: a)
        await services.launch(automaticPolling: true)
        let b = try await idle("B")
        let enrollment = try await SyncTestEnrollment(services, b)
        try await until("the request is taken by itself") {
            services.script.pollSleep.pass()
            if case .waitingForJoiner = enrollment.memberSide.phase { return true }
            return false
        }
        await enrollment.memberSide.cancel()
        await enrollment.joinerSide.cancel()
    }

    /// A joining Mac takes its steps through the services too: its coordinator only lists and reads, and starts no engine.
    func testAJoiningMacBorrowsTheCoordinator() async throws {
        let a = try mac("A"), b = try await idle("B")
        try await a.found()
        try await assertUnavailable(.noLibrary) { try await b.sync.withCoordinator { _ in } }
        XCTAssertEqual(b.log.events, [])
        _ = try b.mac.vault.beginSyncBinding(libraryID: Mac.libraryID, userRecordName: Mac.account)
        let transcript = Mac.transcript("B"), member = a.card
        let early = try await b.sync.withCoordinator { try await $0.join(transcript: transcript, addedBy: member) }
        XCTAssertEqual(early, .noAdd, "the Add is not there yet")
        try await a.add(b.mac)
        let joined = try await b.sync.withCoordinator { try await $0.join(transcript: transcript, addedBy: member) }
        XCTAssertEqual(joined, .joined)
        XCTAssertEqual(b.log.count(.made), 1, "one coordinator for every step")
        XCTAssertTrue(b.log.events.allSatisfy { [.made, .scan, .read, .returned].contains($0) }, "\(b.log.events)")
        XCTAssertNil(b.sync.running?.schedule, "no member yet")
        XCTAssertEqual(b.state, .unfinished)
    }

    // MARK: Helpers

    /// How many messages of a kind either Mac has sent.
    private func sent(_ kind: MessageKind) -> Int { inbox.sentEnvelopes.count { $0.kind == Int64(kind.rawValue) } }

    /// An enrollment as a member stores it, from a session of its own.
    private func enrollment() async throws -> SyncEnrollment {
        var stored: SyncEnrollment?
        let enrollment = try await SyncTestEnrollment(try await idle("C"), try await idle("D")) { stored = .appending($0) }
        _ = try await enrollment.confirm()
        await enrollment.memberSide.tick()
        enrollment.memberSide.finish()
        return try XCTUnwrap(stored)
    }

    private func assertUnavailable(_ state: SyncServicesState, line: UInt = #line, _ body: () async throws -> Void) async throws {
        await assertThrows(SyncUnavailable(state: state), line: line, body)
    }
}

/// Holds whoever passes until it is open. A task that is cancelled while it waits opens it, so that a test which fails still ends.
actor SyncGate {
    private var isOpen = false
    private var hasArrived = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var watching: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        hasArrived = true
        for continuation in watching { continuation.resume() }
        watching = []
        guard !isOpen else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append($0) }
        } onCancel: {
            Task { await open() }
        }
    }

    func arrived() async {
        guard !hasArrived else { return }
        await withCheckedContinuation { watching.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}
