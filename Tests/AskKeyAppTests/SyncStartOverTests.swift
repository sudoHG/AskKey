import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The library is gone from iCloud (credential-sync spec → Removal, leaving, erase and reset): a member starts over with a new
/// one, or joins the one with which another Mac has. A and B run the App's device services. Synthetic values only.
final class SyncStartOverTests: SyncMergeFlowTestCase {
    private func startingOver(_ services: SyncServicesMac) throws -> SyncStartOver { try XCTUnwrap(services.devices.syncStartOver) }
    private func binding(_ services: SyncServicesMac) throws -> SyncBindingPayload { try XCTUnwrap(services.mac.vault.syncBinding()) }
    private func library(_ services: SyncServicesMac) throws -> SyncID { try XCTUnwrap(SyncID(rawValue: binding(services).libraryID)) }

    private static let reason = ManagementAuthenticationAction.startSyncedLibrary.reasonKey

    /// A and B were members of one library, and both have found it gone.
    private func startWithoutTheLibrary(allowingRemote: Bool? = true) async throws {
        try await startAsMembers()
        for services in [a!, b!] {
            if let allowingRemote { try services.mac.vault.saveSyncAllowRemote(allowingRemote, libraryID: Mac.libraryID) }
            else { services.mac.library.keys.deviceItems[.syncAllowRemote] = Data([0]) }
        }
        server.deleteZone(Mac.libraryID)
        for services in [a!, b!] { try await findItGone(services) }
    }

    private func findItGone(_ services: SyncServicesMac) async throws {
        services.devices.screenDidUnlockOrWake()
        try await until("\(services.mac.name) finds the library gone") { services.sync.goneBinding != nil }
    }

    /// The Mac is a member of a library of its own, alone, with everything it has, and `prompts` were needed.
    private func assertItHasStartedOver(_ services: SyncServicesMac, _ own: [String], allowsRemote: SyncAllowRemoteValue = .on, prompts: Int = 1,
                                        _ message: String = "", line: UInt = #line) async throws {
        XCTAssertEqual(try startingOver(services).state, .founded, message, line: line)
        try await rest(services, "it has uploaded everything: \(message)", made: services.log.count(.made), line: line) {
            services.status?.fetchFailure == nil
        }
        let library = try library(services)
        XCTAssertNotEqual(library, Mac.libraryID, message, line: line)
        XCTAssertEqual(try binding(services).isMember, true, message, line: line)
        XCTAssertEqual(try binding(services).offersRecoveryKey, true, message, line: line)
        XCTAssertEqual(try services.mac.credentials, own, message, line: line)
        XCTAssertEqual(try services.mac.vault.syncAllowRemote(libraryID: library), allowsRemote, message, line: line)
        XCTAssertEqual(server.records(in: library).count { $0.name.hasPrefix("i_") }, own.count, message, line: line)
        let chain = try await chain(services)
        XCTAssertEqual(chain.path.map(\.kind), [.found], message, line: line)
        XCTAssertEqual(services.script.authenticationReasons, .init(repeating: Self.reason, count: prompts), message, line: line)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, message, line: line)
    }

    // MARK: Without a stop

    /// One prompt, and the new library has everything that this Mac has. Use Allow from other Macs stays as it was; a value
    /// that does not read is off. Two Macs that start over have two libraries.
    func testStartOver() async throws {
        for allowsRemote in [true, false, nil] {
            try await startWithoutTheLibrary(allowingRemote: allowsRemote)
            let name = "remote: \(String(describing: allowsRemote))", own = try a.mac.credentials
            let count = try await startingOver(a).decisionsEnding()
            XCTAssertEqual(count, 0, name)
            try await startingOver(a).begin()
            try await assertItHasStartedOver(a, own, allowsRemote: allowsRemote == true ? .on : .off, name)
            try startingOver(a).dismiss()
            XCTAssertEqual(try startingOver(a).state, .idle, name)

            XCTAssertNotNil(b.sync.goneBinding, "nothing has changed on B")
            try await startingOver(b).begin()
            try await assertItHasStartedOver(b, own, allowsRemote: allowsRemote == true ? .on : .off, name)
            XCTAssertNotEqual(try library(a), try library(b), name)
            XCTAssertEqual(server.libraries.count, 2, name)
        }
    }

    /// What a freeze has lowered stays so, and is what the new library gets. A counter mark that does not open goes, or nothing
    /// would ever reach the new one either.
    func testFromAStateInWhichNothingWasSent() async throws {
        for isMark in [false, true] {
            try await startAsMembers()
            try a.mac.set("SYNTHETIC-A", .allowed)
            try await rest(a, "it has synced")
            if isMark {
                a.mac.library.keys.deviceItems[.syncWriterMark] = Data([0])
                a.devices.screenDidUnlockOrWake()
                try await until("it says so") { a.status?.isCounterMarkRefused == true }
            } else {
                insert(try await b.mac.head(1_000, at: 9, digest: Mac.digest("other")))
                a.devices.screenDidUnlockOrWake()
                try await until("it is frozen") { a.status?.freeze != nil }
            }
            server.deleteZone(Mac.libraryID)
            try await findItGone(a)
            let own = try a.mac.credentials
            XCTAssertEqual(own.contains("SYNTHETIC-A = synthetic-value, allowed"), isMark)
            try await startingOver(a).begin()
            try await assertItHasStartedOver(a, own, "a mark: \(isMark)")
        }
    }

    // MARK: Refused

    /// While the library is there, or nobody has looked, nobody is asked. Without the consent, or if the founding cannot be
    /// stored, nothing has changed.
    func testWhatLeavesEverythingAsItIs() async throws {
        try await startAsMembers()
        await assertThrows(SyncLibraryObstacle.notGone) { try await startingOver(a).begin() }
        XCTAssertEqual(a.script.authenticationReasons, [])
        server.deleteZone(Mac.libraryID)
        try await findItGone(a)
        let before = try binding(a)

        a.script.authenticationResults = [.cancelled]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await startingOver(a).begin() }
        a.script.duringAuthentication = { self.a.mac.vault.endManagementSession() }
        await assertThrows(VaultError.managementAuthenticationRequired) { try await startingOver(a).begin() }
        try a.mac.vault.beginManagementSession(using: .accepted)
        // Another account has signed in under the prompt.
        a.script.duringAuthentication = {
            self.a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            await self.a.devices.accountMayHaveChanged()
            try? await self.until("it has stopped") { self.a.state == .waiting(.accountChanged) }
        }
        await assertThrows(SyncLibraryObstacle.unavailable(.waiting(.accountChanged))) { try await startingOver(a).begin() }
        a.script.duringAuthentication = nil
        await assertThrows(SyncLibraryObstacle.unavailable(.waiting(.accountChanged))) { try await startingOver(a).begin() }
        a.mac.backend.accountState = .available(userRecordName: Mac.account)
        await a.devices.accountMayHaveChanged()
        try await findItGone(a)

        try a.mac.execute("CREATE TRIGGER synthetic BEFORE INSERT ON sync_state BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
        await assertThrows(SyncLibraryObstacle.failed(.other)) { try await startingOver(a).begin() }
        try a.mac.execute("DROP TRIGGER synthetic")
        XCTAssertEqual(try startingOver(a).state, .idle)
        XCTAssertEqual(try binding(a), before)
        XCTAssertNotNil(a.sync.goneBinding)
        XCTAssertEqual(server.libraries, [])
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
    }

    /// A fetch under the prompt finds the library again, so nothing takes its place.
    func testALibraryThatIsBackUnderThePrompt() async throws {
        try await startAsMembers()
        a.log.fetchError = .zoneMissing
        try await findItGone(a)
        let before = try binding(a)
        a.script.duringAuthentication = {
            self.a.log.fetchError = nil
            self.a.mac.clock.advance(by: 3_600)
            self.a.devices.screenDidUnlockOrWake()
            try? await self.until("it is there again") { self.a.sync.goneBinding == nil }
        }
        await assertThrows(SyncLibraryObstacle.notGone) { try await startingOver(a).begin() }
        XCTAssertEqual(try binding(a), before)
        XCTAssertEqual(try startingOver(a).state, .idle)
        XCTAssertEqual(server.libraries, [Mac.libraryID])
    }

    // MARK: Stops

    private struct Stop {
        let name: String
        let prepare: (InMemorySyncTransport) -> Void
        /// The Found is in CloudKit.
        var isSaved = false
    }

    private let stops = [
        Stop(name: "before the zone", prepare: { $0.failNext(.createZone, with: .other) }),
        Stop(name: "the Found is not saved", prepare: { $0.failNext(.send, with: .other) }),
        Stop(name: "the Found's answer is lost", prepare: { $0.failNext(.send, with: .other, after: 1) }, isSaved: true),
    ]

    /// B's founding has stopped there, and this Mac is in no library. The consent stands until the App quits.
    private func startAndStop(_ stop: Stop, relaunches: Bool) async throws {
        try await startWithoutTheLibrary()
        a.prepare(stop.prepare)
        try await startingOver(a).begin()
        XCTAssertEqual(try startingOver(a).state, .stopped(.failed(.other)), stop.name)
        try await until("it is in no library") { a.state == .unfinished }
        XCTAssertNotEqual(try library(a), Mac.libraryID, stop.name)
        if relaunches {
            try await launchAgain(a)
            try await until("the founding waits") { a.state == .unfinished }
            XCTAssertEqual(try startingOver(a).state, .idle, stop.name)
        }
    }

    /// It goes on with the same library, and asks again only if the Found is still to be sent after a relaunch.
    func testAStop() async throws {
        for stop in stops {
            for relaunches in [false, true] {
                let name = "\(stop.name), relaunched: \(relaunches)"
                try await startAndStop(stop, relaunches: relaunches)
                let own = try a.mac.credentials, library = try library(a)
                if relaunches, !stop.isSaved {
                    a.script.authenticationResults = [.cancelled]
                    await assertStops(nil, name)
                }
                try await startingOver(a).proceed()
                try await assertItHasStartedOver(a, own, prompts: relaunches && !stop.isSaved ? 3 : 1, name)
                XCTAssertEqual(try self.library(a), library, name)
            }
        }
    }

    private func assertStops(_ obstacle: SyncLibraryObstacle?, _ message: String, line: UInt = #line) async {
        do {
            try await startingOver(a).proceed()
            XCTAssertEqual(try startingOver(a).state, .stopped(obstacle), message, line: line)
        } catch { XCTFail("\(error)", line: line) }
    }

    /// Given up, it leaves this Mac in no library, unless the new one is in iCloud by then.
    func testOneThatIsGivenUp() async throws {
        for stop in stops {
            for relaunches in [false, true] {
                let name = "\(stop.name), relaunched: \(relaunches)"
                try await startAndStop(stop, relaunches: relaunches)
                let own = try a.mac.credentials, isGone = try await startingOver(a).giveUp()
                XCTAssertEqual(isGone, !stop.isSaved, name)
                XCTAssertEqual(try a.mac.credentials, own, name)
                guard isGone else {
                    XCTAssertEqual(try startingOver(a).state, .stopped(nil), name)
                    try await startingOver(a).proceed()
                    try await assertItHasStartedOver(a, own, name)
                    continue
                }
                XCTAssertEqual(try startingOver(a).state, .idle, name)
                try await until("it is in no library: \(name)") { a.state == .noLibrary }
                XCTAssertNil(try a.mac.vault.syncBinding(), name)
                await assertThrows(SyncLibraryObstacle.unavailable(.noLibrary)) { try await startingOver(a).begin() }
                try await startingOver(a).proceed()
                XCTAssertEqual(try startingOver(a).state, .idle, "there is nothing to go on with: \(name)")
            }
        }
    }

    /// Before a Found was stored it is over at once, also while a call of it still runs. That one says nothing any more.
    func testGivingUpBeforeTheFoundIsStored() async throws {
        try await startWithoutTheLibrary()
        var hold: InMemorySyncTransport.Hold?
        a.prepare { hold = $0.holdNext(.createZone, at: .request) }
        let begin = Task { try await startingOver(a).begin() }
        try await until("the zone is being created") { hold != nil }
        await hold?.reached()
        let isGone = try await startingOver(a).giveUp()
        XCTAssertTrue(isGone)
        XCTAssertEqual(try startingOver(a).state, .idle)
        await hold?.release()
        try await begin.value
        XCTAssertEqual(try startingOver(a).state, .idle)
        XCTAssertNil(try a.mac.vault.syncBinding())
    }

    /// The prompt is closed for the person: as if they had cancelled it there, also if the system says yes at that moment. After
    /// it nothing is cancelled any more.
    func testThePromptIsClosed() async throws {
        try await startWithoutTheLibrary()
        let start = try startingOver(a), own = try a.mac.credentials, before = try binding(a)
        a.script.duringAuthentication = { start.cancelPrompt() }
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await start.begin() }
        XCTAssertEqual(start.state, .idle)
        XCTAssertEqual(try binding(a), before)

        // One that has begun waits for the person.
        a.script.duringAuthentication = nil
        a.prepare { $0.failNext(.createZone, with: .other) }
        try await start.begin()
        XCTAssertEqual(start.state, .stopped(.failed(.other)))
        start.dismiss()
        a.script.duringAuthentication = { start.cancelPrompt() }
        await start.proceed()
        XCTAssertEqual(start.state, .stopped(nil))

        a.script.duringAuthentication = nil
        let hold = a.hold(.send, at: .request), proceed = Task { await start.proceed() }
        await hold.reached()
        start.cancelPrompt()
        await hold.release()
        await proceed.value
        try await assertItHasStartedOver(a, own, prompts: 4)
    }

    /// Without an answer nobody knows whether the Found is there, so it stays as it is. Giving it up while it runs stops it.
    func testGivingUpWhileItRunsOrWithoutAnAnswer() async throws {
        try await startWithoutTheLibrary()
        var hold: InMemorySyncTransport.Hold?
        a.prepare { hold = $0.holdNext(.send, at: .request) }
        let begin = Task { try await startingOver(a).begin() }
        try await until("the Found is on its way") { hold != nil }
        await hold?.reached()
        XCTAssertEqual(try startingOver(a).state, .founding)
        let giveUp = Task { try await startingOver(a).giveUp() }
        try await until("the consent has ended") { try startingOver(a).state != .founding }
        a.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
        await hold?.release()
        try await begin.value
        do {
            _ = try await giveUp.value
            XCTFail("nobody has said so")
        } catch { XCTAssertEqual(error as? SyncLibraryObstacle, .failed(.networkUnavailable)) }
        XCTAssertEqual(try startingOver(a).state, .stopped(.failed(.networkUnavailable)))
        XCTAssertEqual(try a.mac.vault.unfinishedSyncFounding() != nil, true)
        a.mac.clock.advance(by: 60)
        let isGone = try await startingOver(a).giveUp()
        XCTAssertTrue(isGone)
        XCTAssertNil(try a.mac.vault.syncBinding())
    }

    // MARK: The others

    /// A has started over, and B, which still has the old library's binding, joins the new one. A join that is given up before
    /// its confirmation changes nothing. The confirmation ends the old binding.
    func testTheOtherJoinsTheNewLibrary() async throws {
        try await startWithoutTheLibrary()
        try await startingOver(a).begin()
        try await until("A has sent everything") { await a.isIdle }
        let before = try b.mac.rows(without: ["sqlite_sequence"]), old = try binding(b)

        await a.enrollment.start()
        try await pairWithAsFlow()
        try await join.cancel()
        await a.enrollment.cancel()
        XCTAssertEqual(try b.mac.rows(without: ["sqlite_sequence"]), before)
        XCTAssertEqual(b.sync.goneBinding, old.id)

        try await enroll()
        XCTAssertNotEqual(try binding(b).id, old.id)
        XCTAssertEqual(try library(b), try library(a))
        try await until("A has added B, and sent everything") {
            guard case .added = a.enrollment.state else { return false }
            return await a.isIdle
        }
        try await pass(5 * 60)
        try assertItIsPlanned(by: Self.nameOfA)
        let plan = try XCTUnwrap(join.plan)
        XCTAssertEqual([plan.addedHere, plan.joining, plan.same], [0, 0, 2], "the mapping says that they are the same")
        try await merge()
        try await assertBothShow(["SYNTHETIC-A = synthetic-value, ask", "SYNTHETIC-B = synthetic-value, ask"], "the new library")
        XCTAssertEqual(try b.mac.vault.syncMembers().entries.count { $0.library == (try? library(a)) }, 2)
    }

    /// A Mac was being added when the library went. That does not keep this one from joining another library, and goes with the
    /// old binding.
    func testAnEnrollmentInTheLibraryThatIsGone() async throws {
        try await startAsMembers()
        let transcript = Mac.digest("synthetic"), joiner = a.mac.card
        let enrollment = SyncEnrollment.appending(SyncEnrollmentResult(
            libraryID: Mac.libraryID, memberCard: b.mac.card, memberDisplayName: "B", joinerCard: joiner, joinerDisplayName: "Synthetic",
            transcript: transcript, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: transcript),
            deadline: b.mac.clock.now().addingTimeInterval(Self.day),
            confirmation: .init(joinerID: joiner.deviceID, transcript: transcript, signature: Data()), sealedConfirmation: nil))
        try b.mac.vault.beginSyncEnrollment(enrollment)
        await assertRefused(.enrollmentOpen) { try self.b.devices.beginSyncPairing() }
        server.deleteZone(Mac.libraryID)
        try await findItGone(b)
        try b.devices.beginSyncPairing().finish()
        XCTAssertEqual(try b.mac.vault.syncEnrollment(), enrollment)
        try await startingOver(b).begin()
        XCTAssertNil(try b.mac.vault.store.readSyncTables { try $0.state(.enrollment) })
        XCTAssertEqual(try startingOver(b).state, .founded)
    }
}
