import AskKeyDevicesTestSupport
import AskKeyTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A Mac that joins a library, from the pasted link until its confirmation is with CloudKit (credential-sync spec →
/// Enrollment pairing, State machines → Joining). Synthetic values only.
final class SyncEnrollmentJoinTests: SyncJoinTestCase {
    /// One authentication, one confirmation, one scan once the tip has changed, and B's library is as it was.
    func testAJoinUpToTheLibrary() async throws {
        try await beginPairing()
        XCTAssertNil(join.state, "the pairing's phase says it")
        XCTAssertEqual(join.pairing?.phase, .waitingForChallenge)
        try await confirm()
        XCTAssertEqual(join.state?.memberName, "A")
        XCTAssertEqual(b.script.authenticationReasons, ["join a synced library"])
        XCTAssertEqual(submissions.count, 1)
        XCTAssertNil(b.devices.syncPairing, "the sheet can close")
        try assertItWaits()
        XCTAssertEqual(try stored?.isUnsent, false)
        XCTAssertEqual(try stored?.userRecordName, Mac.account)
        XCTAssertEqual(b.state, .unfinished)

        await enrollment.memberSide.tick()
        let verified = try XCTUnwrap(verified)
        XCTAssertEqual([verified.transcript, verified.enrollmentTag], [enrolled.transcript, enrolled.enrollmentTag])
        XCTAssertEqual(verified.deadline, enrolled.deadline)
        enrollment.memberSide.finish()
        let scans = scans, add = try await add()
        try await pass(5 * 60)
        try assertItIs(.found)
        XCTAssertEqual(try b.mac.admission, add.digest)
        XCTAssertEqual(self.scans, scans + 1)
        XCTAssertEqual(b.log.count(.made), 1, "one coordinator for every step")
        XCTAssertEqual([b.log.count(.fetch), b.log.count(.send)], [0, 0], "no engine, and nothing is sent")
        XCTAssertEqual(b.script.authenticationReasons.count, 1)
        // It waits for the merge, and reads nothing while nothing changes.
        try await pass(Self.day)
        try assertItIs(.found)
        XCTAssertEqual(self.scans, scans + 1)
        let isListed = try await isListed(add)
        XCTAssertTrue(isListed)
    }

    /// Before anything is created: no identity, no session, no transport.
    func testWhatBeginsNoJoin() async throws {
        try await start()
        let memberSide = try a.devices.beginSyncPairing()
        try await memberSide.prepare()
        let link = try await SyncTestEnrollment.show(memberSide, a).text
        let c = services(on: try mac("C"))
        await c.launch()
        for text in ["", "synthetic", PairingQRPayload.prefix + "synthetic", String(link.dropLast()), " " + link] {
            do {
                try await c.join.join(linkText: text)
                XCTFail("it began with \(text.count) characters")
            } catch { XCTAssertTrue(error is PairingQRPayloadError, "\(error)") }
        }
        c.script.managementActive = false
        await assertRefused(.devices(.managementRequired)) { try await c.join.join(linkText: link) }
        c.script.managementActive = true
        c.mac.clock.advance(by: 5 * 60)
        await assertThrows(PairingQRPayloadError.expired) { try await c.join.join(linkText: link) }
        XCTAssertNil(c.join.pairing)
        XCTAssertEqual(c.mac.library.keys.deviceItems, [:])
        XCTAssertEqual(c.log.events, [])

        // A member joins no other library, and one that founds or joins finishes that first.
        memberSide.finish()
        await assertRefused(.inLibrary) { try await self.a.join.join(linkText: link) }
        let d = try await idle("D")
        _ = try d.mac.vault.beginSyncBinding(libraryID: .random(), userRecordName: Mac.account)
        await assertRefused(.unfinished) { try await d.join.join(linkText: link) }
        for services in [a!, d] { XCTAssertNil(services.devices.syncPairing) }
    }

    /// A declined prompt signs nothing, and the person may confirm again. So may one whose code was wrong.
    func testAPromptThatIsDeclined() async throws {
        try await beginPairing()
        let code = try await enrollment.consent().formatted
        await assertThrows(DeviceMessengerError.codeRequired) { try await self.join.confirm() }
        XCTAssertEqual(b.script.authenticationReasons, [], "code 2 comes first")
        try await join.enterCode(code)
        b.script.authenticationResults = [.cancelled]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await self.join.confirm() }
        XCTAssertNil(try stored)
        XCTAssertEqual(submissions, [])
        XCTAssertEqual(enrollment.joinerSide.isOpen, true)
        try await join.confirm()
        try await rest()
        XCTAssertEqual(submissions.count, 1)
        try assertItWaits()
    }

    /// The sheet for a phone may stand where its own confirmation comes next. It neither authorizes this one nor is used up by
    /// it: each asks for itself, under its own reason.
    func testAPhoneSheetBesideIt() async throws {
        try await beginPairing()
        try await join.enterCode(try await enrollment.consent().formatted)
        let phone = SoftwareDeviceIdentity(), sheet = PairingSheetState.codeAccepted(
            peer: PairingPeer(deviceID: phone.deviceID, platform: .iOS, displayName: "Pocket phone"))
        b.devices.pairing = sheet
        b.script.duringAuthentication = { XCTAssertFalse(self.b.devices.isAuthenticatingPairing) }
        b.script.authenticationResults = [.cancelled]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await self.join.confirm() }
        try await join.confirm()
        try await rest()
        XCTAssertEqual(b.script.authenticationReasons, ["join a synced library", "join a synced library"])
        XCTAssertEqual(submissions.count, 1)
        try assertItWaits()
        XCTAssertEqual(b.devices.pairing, sheet)
        XCTAssertFalse(b.mac.vault.deviceState.isAuthorized(phone.deviceID))
        b.devices.pairing = nil
    }

    /// Whatever ends the session while the prompt is open: nothing is signed, stored or sent, and the prompt closes.
    func testASessionThatEndsUnderThePrompt() async throws {
        let ends: [(String, () async -> Void)] = [
            ("the person cancels", { try? await self.join.cancel() }),
            ("management is locked", {
                self.b.script.managementActive = false
                await self.b.devices.managementSessionEnded()
            }),
            ("another account", {
                self.b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
                await self.b.devices.accountMayHaveChanged()
            }),
            ("the gate closes and opens, which the next poll finds", {
                self.b.mac.reopenGate()
                await self.enrollment.joinerSide.tick()
            }),
            ("the device services close", { self.b.devices.stopServices() }),
        ]
        for (name, end) in ends {
            try await beginPairing()
            try await join.enterCode(try await enrollment.consent().formatted)
            var isClosed = false
            b.script.duringAuthentication = {
                await end()
                for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
                isClosed = Task.isCancelled
            }
            do {
                try await join.confirm()
                XCTFail("it confirmed: \(name)")
            } catch {}
            b.script.duringAuthentication = nil
            XCTAssertTrue(isClosed, name)
            try await rest()
            XCTAssertNil(try stored, name)
            XCTAssertEqual(submissions, [], name)
            XCTAssertEqual(try b.mac.rows().filter { $0.hasPrefix("sync_") }, [], name)
            XCTAssertNil(join.state, name)
        }
    }

    /// It is stored before anything hands it over, so whatever stops the App then, it is sent after a relaunch.
    func testTheConfirmationIsStoredFirst() async throws {
        try await beginPairing()
        let vault = b.mac.vault, states = OSAllocatedUnfairLock(initialState: [Bool]())
        inbox.beforeSubmission = { envelope in
            guard envelope.kind == Int64(MessageKind.pairingConfirmation.rawValue) else { return }
            let isStored = (try? vault.unfinishedSyncJoin())?.isUnsent == true
            states.withLock { $0.append(isStored) }
        }
        try await confirm()
        XCTAssertEqual(states.withLock { $0 }, [true])
    }

    /// If it cannot be stored, the enrollment ends on this Mac, and nobody has the confirmation.
    func testAConfirmationThatCannotBeStored() async throws {
        try await beginPairing()
        try await join.enterCode(try await enrollment.consent().formatted)
        try execute("CREATE TRIGGER synthetic BEFORE INSERT ON sync_state BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
        do {
            try await join.confirm()
            XCTFail("it was stored")
        } catch {}
        try execute("DROP TRIGGER synthetic")
        XCTAssertFalse(enrollment.joinerSide.isOpen)
        try await assertItEnded(nil)
        XCTAssertEqual(submissions, [])
    }

    func execute(_ sql: String) throws { try b.mac.vault.store.db.write { try $0.execute(sql: sql) } }

    // MARK: Sending it

    /// The same bytes every few seconds until CloudKit has them, and then never again.
    func testTheConfirmationIsSentUntilCloudKitHasIt() async throws {
        try await beginPairing()
        try await confirm(failing: Array(repeating: .networkUnavailable, count: 100))
        XCTAssertEqual(submissions.count, 1)
        XCTAssertEqual(try stored?.isUnsent, true)
        try assertItWaits(.failed(.networkUnavailable))
        XCTAssertEqual(requests, 0, "no Add can come of it yet")
        try await pass(5)
        XCTAssertEqual(submissions.count, 2)
        // At once when the gate is open again, and after a relaunch.
        await b.devices.accountMayHaveChanged()
        try await rest()
        let count = submissions.count
        XCTAssertGreaterThan(count, 2)
        inbox.failNextSends(with: [])
        try await relaunch()
        XCTAssertEqual(submissions, Array(repeating: submissions[0], count: count + 1), "never signed or sealed anew")
        XCTAssertEqual(try stored?.isUnsent, false)
        XCTAssertEqual(requests, 1)
        await enrollment.memberSide.tick()
        XCTAssertEqual(verified?.transcript, enrolled.transcript)
        try await relaunch()
        try await pass(Self.hour)
        XCTAssertEqual(submissions.count, count + 1)
    }

    /// CloudKit may ask to wait. Neither the gate nor a wake shortens that, and it ends with the confirmation's own time.
    func testItWaitsAsLongAsCloudKitAsks() async throws {
        try await beginPairing()
        try await confirm(failing: [.rateLimited(retryAfter: 60)])
        try await pass(59)
        await b.devices.accountMayHaveChanged()
        b.devices.screenDidUnlockOrWake()
        join.isWatched = true
        try await rest()
        XCTAssertEqual(submissions.count, 1)
        try assertItWaits(.failed(.rateLimited(retryAfter: 60)))
        try await pass(1)
        XCTAssertEqual(submissions.count, 2)
        XCTAssertEqual(try stored?.isUnsent, false)

        try await beginPairing()
        try await confirm(failing: [.rateLimited(retryAfter: Self.day)])
        try await pass(try XCTUnwrap(submissions.first).expiresAt.timeIntervalSince(b.mac.clock.now()) - 1)
        XCTAssertEqual(requests, 0)
        try await pass(1)
        XCTAssertEqual(requests, 1, "it may have got through all the same")
        XCTAssertEqual(submissions.count, 1)
    }

    /// An answer that is lost says nothing, whether or not the record was saved, and the next try finds out.
    func testAConfirmationWhoseAnswerIsLost() async throws {
        for isSaved in [true, false] {
            for relaunches in [true, false] {
                let name = "saved: \(isSaved), relaunched: \(relaunches)"
                try await beginPairing()
                try await confirm(failing: [.connectionLost])
                if isSaved { inbox.insert(try XCTUnwrap(submissions.first), intoInboxOf: a.mac.card.deviceID) }
                if relaunches { try await relaunch() } else { try await pass(5) }
                XCTAssertEqual(submissions.count, 2, name)
                XCTAssertEqual(try stored?.isUnsent, false, name)
                await enrollment.memberSide.tick()
                XCTAssertEqual(verified?.transcript, enrolled.transcript, name)
                try await add()
                try await pass(5 * 60)
                try assertItIs(.found, nil, name)
            }
        }
    }

    /// Its own time over, it is not sent any more, but one that got through unnoticed may still bring an Add.
    func testAConfirmationWhoseTimeIsOver() async throws {
        for comesLate in [true, false] {
            try await beginPairing()
            try await confirm(failing: Array(repeating: .networkUnavailable, count: 1_000))
            let expiry = try XCTUnwrap(submissions.first).expiresAt
            try await pass(expiry.timeIntervalSince(b.mac.clock.now()) - 1)
            let count = submissions.count
            XCTAssertGreaterThan(count, 100)
            XCTAssertEqual(requests, 0)
            await quit()
            advance(by: 1)
            inbox.failNextSends(with: [])
            await b.launch()
            try await rest()
            XCTAssertEqual(submissions.count, count, "after a relaunch past its time")
            XCTAssertEqual(requests, 1)
            if comesLate {
                try await add()
                try await pass(5 * 60)
                try assertItIs(.found)
            } else {
                try await passToDeadline(5 * 60)
                try await assertItEnded(.notAdded)
            }
            XCTAssertEqual(submissions.count, count)
        }
    }

    /// Under another account, or while nobody can say which, it is not sent and nothing is asked for. It goes on under its own.
    func testAnotherAccount() async throws {
        try await beginPairing()
        try await confirm(failing: [.networkUnavailable])
        b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await b.devices.accountMayHaveChanged()
        try await rest()
        for time in [30, Self.day / 2] {
            try await pass(time)
            try assertItWaits(.unavailable(.waiting(.accountChanged)))
            XCTAssertEqual(submissions.count, 1)
            XCTAssertEqual(requests, 0)
        }
        try await relaunch()
        XCTAssertEqual(requests, 0)
        try assertItWaits(.unavailable(.waiting(.accountChanged)))
        b.mac.backend.accountState = .available(userRecordName: Mac.account)
        await b.devices.accountMayHaveChanged()
        try await rest()
        try assertItWaits()
        XCTAssertTrue((1...2).contains(requests), "once more if the services open while it asks: \(requests)")
        // The Add came although B thinks that nobody has its confirmation.
        try await add()
        try await pass(5 * 60)
        try assertItIs(.found)
    }

    // MARK: The other Mac cancels

    /// Until the session is over, a cancellation of the member's arrives, with the sheet closed and management locked. It ends
    /// the join at once.
    func testTheMemberCancelsAfterTheConfirmation() async throws {
        for isUnsent in [false, true] {
            try await beginPairing()
            try await confirm(failing: isUnsent ? [.networkUnavailable] : [])
            b.script.managementActive = false
            await b.devices.managementSessionEnded()
            b.mac.vault.endManagementSession()
            try assertItWaits(isUnsent ? .failed(.networkUnavailable) : nil)
            await enrollment.memberSide.cancel()
            try await pass(5 * 60)
            try await assertItEnded(.notAdded, "unsent: \(isUnsent)")
            XCTAssertEqual(b.script.authenticationReasons.count, 1)
        }
    }

    /// So does one that comes after the person has cancelled here too, and then not even the binding is left.
    func testBothCancel() async throws {
        try await beginWaiting()
        try await cancel()
        try await rest()
        try assertItIs(.cancelled)
        await enrollment.memberSide.cancel()
        try await pass(5 * 60)
        try await assertItEnded(nil)
    }

    /// Once the Add is here, it ends nothing.
    func testTheMemberCancelsAfterTheAdd() async throws {
        try await beginWaiting()
        join.isWatched = true
        try await add()
        try await pass(10)
        try assertItIs(.found)
        XCTAssertNotNil(join.session)
        await enrollment.memberSide.cancel()
        try await pass(10)
        XCTAssertNil(join.session, "B has heard it")
        try assertItIs(.found)
    }

    /// The inbox is fetched for it only as long as the session lasts.
    func testTheSessionEndsWithItsTime() async throws {
        try await beginPairing()
        let fetches = OSAllocatedUnfairLock(initialState: 0)
        try await confirm()
        b.mac.backend.beforeFetch = { fetches.withLock { $0 += 1 } }
        try await pass(9 * 60)
        XCTAssertNotNil(join.session)
        XCTAssertEqual(fetches.withLock { $0 }, 1, "with the tip, and at no time of its own")
        try await pass(6 * 60)
        XCTAssertNil(join.session)
        fetches.withLock { $0 = 0 }
        try await pass(Self.hour)
        XCTAssertEqual(fetches.withLock { $0 }, 0)
        try assertItWaits()
    }

    // MARK: Cancel before the confirmation

    /// The other Mac is told, nothing is stored, and nobody has to authenticate.
    func testCancelBeforeTheConfirmation() async throws {
        for steps in 0..<3 {
            try await beginPairing()
            if steps > 0 { _ = try await enrollment.exchangeToCodes() }
            if steps > 1 { try await self.typeCodes() }
            try await join.cancel()
            XCTAssertEqual(join.pairing?.phase, .ended(.cancelled))
            XCTAssertNil(b.devices.syncPairing)
            await enrollment.memberSide.tick()
            XCTAssertEqual(enrollment.memberSide.phase, .ended(.cancelledByPeer), "\(steps)")
            try await assertItEnded(nil)
            XCTAssertEqual(b.script.authenticationReasons, [])
            await assertThrows(DeviceMessengerError.sessionEnded) { try await self.join.confirm() }
            XCTAssertEqual(b.log.events, [])
        }
    }

    /// From the codes on, as `consent` does once both Macs have exchanged them.
    private func typeCodes() async throws {
        guard case .showingJoinerCode(let code, _, _) = enrollment.joinerSide.phase else { return XCTFail("no code") }
        try await enrollment.memberSide.enterCode(code.formatted)
    }
}
