import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The Leave that a local erase tries (credential-sync spec → Removal, leaving, erase and reset). The erase waits for it at
/// most ten seconds, and goes on whatever became of it. Synthetic values only.
final class SyncEraseTests: SyncJoinTestCase {
    /// A, B and C with a credential each, and C's services, whose erase tries a Leave.
    private func launched() async throws -> (c: SyncServicesMac, others: [Mac]) {
        try await closeServices()
        try await startOver()
        let macs = try await synced(["A", "B", "C"]), c = try await launch(on: macs[2])
        c.leavesBeforeErase()
        return (c, Array(macs[..<2]))
    }

    private func assertItIsErased(_ services: SyncServicesMac, _ message: String = "", line: UInt = #line) {
        XCTAssertNil(services.mac.library.keys.appKey, message, line: line)
        XCTAssertEqual(services.mac.library.keys.deviceItems, [:], message, line: line)
        XCTAssertEqual(services.script.authenticationReasons, [], "the erase's own authentication covers it: \(message)", line: line)
    }

    /// The others find the Leave of an erase, which names the last head of the Mac with this `admission`.
    private func assertItHasLeft(_ admission: SyncDigest, _ others: [Mac], _ message: String = "", line: UInt = #line) async throws {
        for _ in 0..<2 { for mac in others { try await mac.sync() } }
        for mac in others {
            let chain = try await mac.pass.chain, leave = chain.path.last { $0.kind == .leave && $0.signer == admission }
            XCTAssertFalse(chain.state.isMember(admission), message, line: line)
            guard case .leave(.localErase, let named?)? = leave?.body else { return XCTFail("no head is named: \(message)", line: line) }
            let head = try XCTUnwrap(mac.keptHead(admission), message, line: line)
            XCTAssertEqual(named, .init(counter: head.counter, digest: head.digest), message, line: line)
            XCTAssertEqual(try mac.credentials, SyncLeaveTests.shared, message, line: line)
            XCTAssertEqual(try mac.vault.syncHolds(), [], message, line: line)
        }
    }

    // MARK: A member

    /// Nobody is asked again, and what CloudKit has stays with the others. With another Mac's Leave pending, its Rotate goes
    /// first.
    func testAMemberLeaves() async throws {
        for isPending in [false, true] {
            let (c, others) = try await launched(), admission = try c.mac.admission
            if isPending { try await others[1].leave() }
            try await c.erase()
            assertItIsErased(c, "pending: \(isPending)")
            try await assertItHasLeft(admission, isPending ? [others[0]] : others, "pending: \(isPending)")
        }
    }

    /// Something is being uploaded, and does not end. It goes with the erase.
    func testAnUploadThatDoesNotEnd() async throws {
        let (c, others) = try await launched(), admission = try c.mac.admission, hold = c.hold(.send, at: .request)
        try c.mac.change("SYNTHETIC-C", to: large())
        await hold.reached()
        try await c.erase()
        assertItIsErased(c)
        try await assertItHasLeft(admission, others)
    }

    /// The person has begun to leave, and that Leave is stored. It is sent as it is, or another one takes its place.
    func testALeaveThatHasStopped() async throws {
        for isLive in [true, false] {
            let (c, others) = try await launched(), admission = try c.mac.admission, leaving = try XCTUnwrap(c.devices.syncLeaving)
            c.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: false) : nil }
            try await leaving.begin()
            try await until("it has stopped") { leaving.state == .stopped(.failed(.timedOut)) }
            c.log.onSend(nil)
            if !isLive { leaving.cancel() }
            try await c.erase()
            XCTAssertNil(c.mac.library.keys.appKey)
            for mac in others { try await mac.sync() }
            for mac in others {
                let leave = try await mac.pass.chain.path.last { $0.kind == .leave && $0.signer == admission }
                guard case .leave(let reason, _?)? = leave?.body else { return XCTFail("it has not left") }
                XCTAssertEqual(reason, isLive ? .leaveSync : .localErase)
            }
        }
    }

    /// Without a connection the erase goes on at once: no time passes here.
    func testWithoutAConnection() async throws {
        let (c, _) = try await launched(), before = statements
        c.log.fetchError = .networkUnavailable
        try await c.erase()
        assertItIsErased(c)
        XCTAssertEqual(statements, before)
    }

    /// Only the answer to the Leave is lost, so it is there all the same.
    func testALostAnswer() async throws {
        let (c, others) = try await launched(), admission = try c.mac.admission
        c.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: true) : nil }
        try await c.erase()
        assertItIsErased(c)
        try await assertItHasLeft(admission, others)
    }

    /// Before anything was read since the launch, it tries all the same.
    func testBeforeTheFirstFetchHasEnded() async throws {
        let (c, others) = try await launched(), admission = try c.mac.admission
        c.log.fetchError = .other
        try await launchAgain(c)
        try await until("the fetch has failed") { c.status?.fetchFailure == .other }
        c.log.fetchError = nil
        c.leavesBeforeErase()
        try await c.erase()
        assertItIsErased(c)
        try await assertItHasLeft(admission, others)
    }

    /// No answer comes, to whatever is asked. After ten seconds the erase goes on, and nothing is sent any more. What was on
    /// its way may still arrive.
    func testWithoutAnAnswer() async throws {
        for call in [InMemorySyncTransport.Call.fetch, .send, nil] {
            let (c, others) = try await launched(), admission = try c.mac.admission, before = statements
            let name = call.map { "\($0)" } ?? "the Leave"
            let gate = SyncGate(), hold = call.map { c.hold($0, at: .request, ignoringCancel: true) }
            if call == nil {
                c.log.onSend { batch in
                    if batch.hasStatement { await gate.pass() }
                    return nil
                }
            }
            var isOver = false
            let erase = Task {
                try await c.erase()
                isOver = true
            }
            if let hold { await hold.reached() } else { await gate.arrived() }
            c.mac.clock.advance(by: 9.9)
            for _ in 0..<500 { await Task.yield() }
            XCTAssertFalse(isOver, name)
            XCTAssertNotNil(c.mac.library.keys.appKey, name)
            c.mac.clock.advance(by: 0.1)
            try await erase.value
            assertItIsErased(c, name)
            await gate.open()
            await hold?.release()
            await settle(c)
            // The permit has ended with the ten seconds, so what the transport did not have by then never goes.
            XCTAssertEqual(statements, before, name)
            XCTAssertEqual(c.state, .undetermined, name)
            for mac in others {
                try await mac.sync()
                let chain = try await mac.pass.chain
                XCTAssertTrue(chain.state.isMember(admission), name)
            }
        }
    }

    /// The window is closed and the management session ends while it waits. Both go on: the Leave and the erase.
    func testTheWindowIsClosedDuringTheWait() async throws {
        let (c, others) = try await launched(), admission = try c.mac.admission, hold = c.hold(.send, at: .request)
        let erase = Task { try await c.erase() }
        await hold.reached()
        c.script.managementActive = false
        c.mac.vault.endManagementSession()
        await c.devices.managementSessionEnded()
        await hold.release()
        try await erase.value
        assertItIsErased(c)
        try await assertItHasLeft(admission, others)
    }

    /// What refuses the erase comes before the Leave.
    func testWhatRefusesTheEraseSendsNothing() async throws {
        let (c, _) = try await launched(), before = statements, events = c.log.events
        await assertThrows(LocalVaultEraseError.confirmationMismatch) { try await c.erase(word: "erase") }
        c.mac.vault.endManagementSession()
        await assertThrows(VaultError.managementAuthenticationRequired) { try await c.erase() }
        await settle(c)
        XCTAssertEqual(c.log.events, events)
        XCTAssertEqual(statements, before)
        XCTAssertTrue(c.isRunning)
    }

    /// The erase fails after the Leave, or the App has quit there. Going on with it, at the next launch, tries none.
    func testAnEraseThatIsInterruptedAfterTheLeave() async throws {
        let (c, others) = try await launched(), admission = try c.mac.admission, before = statements.count
        let library = c.mac.library.directory.appendingPathComponent("library").path
        func protect(_ isOn: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: isOn ? 0o500 : 0o700], ofItemAtPath: library)
        }
        c.mac.vault.setDeviceServicesStopHandler { [devices = c.devices!] in
            MainActor.assumeIsolated {
                devices.stopForLocalErase()
                try? protect(true)
            }
        }
        do {
            try await c.erase()
            XCTFail("the files cannot be deleted")
        } catch {}
        try protect(false)
        XCTAssertNotNil(c.mac.library.keys.appKey)
        XCTAssertEqual(statements.count, before + 1)
        let events = c.log.events
        try c.mac.vault.recoverInterruptedLocalErase()
        assertItIsErased(c)
        await settle(c)
        XCTAssertEqual(c.log.events.filter { $0 != .cancel }, events.filter { $0 != .cancel })
        try await assertItHasLeft(admission, others)
    }

    /// The erase cannot begin after a wait without an answer. The library is still there, so the Leave does not go any more, and
    /// this Mac syncs on.
    func testAnEraseThatFailsAfterTheWait() async throws {
        let (c, others) = try await launched(), before = statements, gate = SyncGate()
        c.log.onSend { batch in
            if batch.hasStatement { await gate.pass() }
            return nil
        }
        let folder = c.mac.vault.localEraseJournalURL.deletingLastPathComponent().path
        let erase = Task { try await c.erase() }
        await gate.arrived()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        c.mac.clock.advance(by: 10)
        do {
            try await erase.value
            XCTFail("its journal cannot be written")
        } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        await gate.open()
        await settle(c)
        XCTAssertNotNil(c.mac.library.keys.appKey)
        XCTAssertEqual(statements, before)
        try c.mac.change("SYNTHETIC-C", to: "synthetic-after")
        try await rest(c, "it is sent")
        try await others[0].sync()
        XCTAssertEqual(try others[0].credentials, try c.mac.credentials)
        XCTAssertEqual(statements, before)
    }

    // MARK: Any other Mac

    /// At an open fork a Leave would have to follow a branch, and only the person chooses one. For the other states in which
    /// sync cannot go on, see `SyncLeaveTests`.
    func testAtAnOpenFork() async throws {
        let (c, others) = try await launched()
        _ = try await fork(others[0], { try await others[0].rotate() }, { try await others[1].rotate() })
        c.devices.screenDidUnlockOrWake()
        try await until("the fork is here") { c.status?.freeze == .fork }
        await settle(c)
        let before = statements, events = c.log.events.filter { ![.cancel, .returned].contains($0) }
        try await c.erase()
        assertItIsErased(c)
        XCTAssertEqual(c.log.events.filter { ![.cancel, .returned].contains($0) }, events)
        XCTAssertEqual(statements, before)
    }

    /// In no library, and in the middle of a founding, it erases as ever, and asks nobody.
    func testWithoutALibrary() async throws {
        for isFounding in [false, true] {
            try await start()
            b.leavesBeforeErase()
            if isFounding {
                _ = try b.mac.vault.beginSyncFounding(libraryID: Mac.id("next library"), as: b.mac.member, allowRemote: true, userRecordName: Mac.account)
                b.sync.compare()
                try await until("it says so") { self.b.state == .unfinished }
            }
            let before = statements
            try await b.erase()
            assertItIsErased(b, "founding: \(isFounding)")
            XCTAssertEqual(b.log.events, [], "founding: \(isFounding)")
            XCTAssertEqual(statements, before)
        }
    }

    /// A Mac that joins leaves once it is on the list, and names no head. Before that there is nothing to leave.
    func testAMacThatJoins() async throws {
        for isAdded in [false, true] {
            for isCancelled in [false, true] {
                let name = "added: \(isAdded), cancelled: \(isCancelled)"
                try await beginWaiting()
                b.leavesBeforeErase()
                var add: SyncStatement?
                if isAdded {
                    add = try await self.add()
                    try await pass(5 * 60)
                    try assertItIsPlanned(nil, name)
                }
                if isCancelled {
                    // The Leave of the cancel does not get through.
                    b.log.onSend { _ in .init(error: .timedOut, isSaved: false) }
                    try await cancel()
                    try await rest()
                    b.log.onSend(nil)
                }
                try manage()
                let before = statements, events = b.log.events
                try await b.erase()
                XCTAssertNil(b.mac.library.keys.appKey, name)
                guard let add else {
                    XCTAssertEqual(b.log.events.filter { ![.cancel, .returned].contains($0) }, events.filter { ![.cancel, .returned].contains($0) }, name)
                    XCTAssertEqual(statements, before, name)
                    continue
                }
                let isListed = try await isListed(add)
                XCTAssertFalse(isListed, name)
                let leave = try await a.sync.withCoordinator { await $0.pass?.chain.path.last { $0.kind == .leave } }
                guard case .leave(let reason, finalHead: nil)? = leave?.body else { return XCTFail("a head is named: \(name)") }
                // The cancel's own Leave is stored, and its consent stands.
                XCTAssertEqual(reason, isCancelled ? .joinCancelled : .localErase, name)
            }
        }
    }
}
