import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What ends an enrollment without another try, and what keeps one from beginning or from going on.
extension SyncEnrollmentMemberTests {
    /// Nothing is signed after it. Once CloudKit has answered, the Add is there, and can be undone by a Remove, or it is not.
    /// A founding that nobody has the Found of is given up with it, and otherwise the library stays.
    func testACancelAtEveryStop() async throws {
        for stop in stops {
            for side in stop.sides {
                let (a, b, result) = try await stopped(stop, side), name = "\(stop.name), \(side.rawValue)"
                let signed = a.mac.identity.approvals
                await a.enrollment.cancel()
                if stop.isAdded {
                    try await assertItIsAdded(a, b, result, offersRemoval: true, name)
                } else {
                    try await assertItIsNotAdded(a, result, name)
                    let binding = try a.mac.vault.syncBinding()
                    XCTAssertEqual(binding != nil, stop.isFounded, name)
                    XCTAssertEqual(binding?.isMember ?? false, stop.isFounded && !stop.stopsTheFounding, name)
                }
                XCTAssertEqual(a.mac.identity.approvals, signed, "nothing is signed: \(name)")
                XCTAssertEqual(a.prompts, 1, name)
            }
        }
    }

    /// Without CloudKit's answer nobody knows, also over a relaunch. The first complete fetch ends it.
    func testACancelWithoutAnAnswerStays() async throws {
        for stop in stops where !stop.stopsTheFounding {
            let (a, b, result) = try await stopped(stop, .member)
            a.log.fetchError = .other
            await a.enrollment.cancel()
            XCTAssertEqual(a.enrollment.state, .ending("B", waitingFor: .failed(.other)), stop.name)
            XCTAssertNotNil(try a.mac.vault.syncEnrollment(), stop.name)
            let signed = a.mac.identity.approvals
            await a.quit()
            await a.launch()
            try await until("CloudKit does not answer") { a.enrollment.state == .ending("B", waitingFor: .failed(.other)) }
            await settle(a)
            a.log.fetchError = nil
            a.devices.screenDidUnlockOrWake()
            if stop.isAdded {
                try await assertItIsAdded(a, b, result, offersRemoval: true, stop.name)
            } else {
                try await assertItIsNotAdded(a, result, stop.name)
            }
            XCTAssertEqual(a.mac.identity.approvals, signed, stop.name)
        }
    }

    /// The Add is on its way, and the answer comes after the cancel.
    func testACancelWhileTheAddIsSent() async throws {
        for isSaved in [false, true] {
            let (a, b) = try await pair(.member), result = try await confirm(a, b)
            let hold = try await takeAndHoldTheAdd(a, at: isSaved ? .reply : .request)
            let cancel = Task { await a.enrollment.cancel() }
            try await until("it is stored") { try a.mac.vault.syncEnrollment()?.isClosed == true }
            await hold.release()
            await cancel.value
            if isSaved {
                try await assertItIsAdded(a, b, result, offersRemoval: true)
            } else {
                try await assertItIsNotAdded(a, result)
            }
        }
    }

    /// The person cancels while the system asks once more, after a relaunch.
    func testACancelWhileTheSystemAsks() async throws {
        for stop in [stops[0], stops[4]] {
            let (a, _, result) = try await stopped(stop, stop.sides[0])
            try await relaunch(a)
            try await until("it is read") { a.enrollment.state == .adding("B", waitingFor: .needsConsent) }
            let signed = a.mac.identity.approvals
            var cancel: Task<Void, Never>?
            a.script.duringAuthentication = {
                cancel = Task { await a.enrollment.cancel() }
                while (try? a.mac.vault.syncEnrollment()?.isClosed) != true { await Task.yield() }
            }
            await a.enrollment.resume()
            await cancel?.value
            a.script.duringAuthentication = nil
            try await assertItIsNotAdded(a, result, stop.name)
            XCTAssertEqual(a.mac.identity.approvals, signed, stop.name)
        }
    }

    // MARK: The deadline

    /// In the last hour before it nothing is signed or sent any more, and a clock that is set back does not change that.
    func testNoAddInTheLastHour() async throws {
        for isSetBack in [false, true] {
            let (a, _, result) = try await stopped(stops[4], .member)
            let last = SyncEnrollmentDerivation.lastHour(before: result.deadline).timeIntervalSince(a.mac.clock.now())
            XCTAssertGreaterThan(last, 0)
            a.mac.clock.advance(by: last)
            let signed = a.mac.identity.approvals
            if isSetBack {
                a.log.fetchError = .other
                await a.enrollment.resume()
                XCTAssertEqual(a.enrollment.state, .ending("B", waitingFor: .failed(.other)))
                a.mac.clock.advance(by: -last)
                a.log.fetchError = nil
            }
            await a.enrollment.resume()
            try await assertItIsNotAdded(a, result)
            XCTAssertEqual(a.mac.identity.approvals, signed)
            XCTAssertEqual(a.prompts, 1)
        }
        // A minute earlier it still goes.
        let (a, b, result) = try await stopped(stops[4], .member)
        a.mac.clock.advance(by: SyncEnrollmentDerivation.lastHour(before: result.deadline).timeIntervalSince(a.mac.clock.now()) - 60)
        await a.enrollment.resume()
        try await assertItIsAdded(a, b, result)
    }

    /// An Add that got through before is found after it, and nothing is sent for it again.
    func testTheDeadlineFindsTheAdd() async throws {
        let (a, b, result) = try await stopped(stops[5], .member)
        await a.quit()
        a.mac.clock.advance(by: result.deadline.timeIntervalSince(a.mac.clock.now()) + 1)
        a.log.fetchError = .other
        await a.launch()
        try await until("its time is over") { a.enrollment.state == .ending("B", waitingFor: .failed(.other)) }
        a.log.fetchError = nil
        a.devices.screenDidUnlockOrWake()
        try await until("the Add is found") { if case .added = a.enrollment.state { true } else { false } }
        XCTAssertTrue(a.enrollment.offersRemoval)
        try await assertItIsAdded(a, b, result, offersRemoval: true)
        XCTAssertEqual(a.prompts, 1)
    }

    /// A founding that did not finish by then is given up, unless CloudKit has the library.
    func testTheDeadlineOfAFounding() async throws {
        for stop in stops where stop.stopsTheFounding {
            let (a, _, result) = try await stopped(stop, .founder)
            a.mac.clock.advance(by: result.deadline.timeIntervalSince(a.mac.clock.now()))
            await a.enrollment.resume()
            try await assertItIsNotAdded(a, result, stop.name)
            XCTAssertEqual(try a.mac.vault.syncBinding() != nil, stop.isFounded, stop.name)
        }
    }

    // MARK: What keeps it from going on

    /// Each of them before anybody is asked. A refusal shows no link and leaves nothing.
    func testWhatKeepsAMemberFromBeginning() async throws {
        let refusals: [(SyncAddRefusal, [String], () async throws -> Void)] = [
            (.full, ["C", "D", "E", "F", "G", "H", "I"], {}),
            (.leavePending, ["C"], { try await self.macs[1].leave() }),
            (.needsNewerVersion, ["C"], {
                var newer = try self.record(try await self.macs[1].rotate().recordName)
                newer.formatVersion = 2
                self.insert(newer)
            }),
            (.forkOpen, ["C", "D"], {
                self.server.ignoresChangeTags = true
                let c = self.macs[1], hold = c.transport.holdNext(.send, at: .request), first = Task { _ = try await c.rotate() }
                await hold.reached()
                _ = try await self.macs[2].rotate()
                await hold.release()
                try await first.value
            }),
            (.frozen, ["C"], { self.insert(try await self.macs[1].head(digest: Mac.digest("synthetic"))) }),
            (.keyMissing, ["C"], {
                var stripped = try self.record(try await self.macs[1].rotate().recordName)
                stripped.envelopes = nil
                self.insert(stripped)
            }),
        ]
        for (refusal, others, prepare) in refusals {
            let (a, _) = try await pair(.member, others: others)
            for other in macs where others.contains(other.name) { try await other.coordinator.refresh() }
            try await prepare()
            let sent = inbox.sentEnvelopes.count
            await a.enrollment.start()
            XCTAssertEqual(a.enrollment.state, .refused(.library(refusal)))
            XCTAssertEqual(inbox.sentEnvelopes.count, sent, "no link: \(refusal)")
            XCTAssertNil(a.devices.syncPairing)
            XCTAssertNil(try a.mac.vault.syncEnrollment())
            XCTAssertEqual(a.prompts, 0)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        }
        let (a, _) = try await pair(.member)
        a.mac.transport.failNext(.fetch, with: .networkUnavailable)
        await a.enrollment.start()
        XCTAssertEqual(a.enrollment.state, .refused(.failed(.networkUnavailable)), "it cannot be read")
        a.mac.clock.advance(by: 60)
        await a.enrollment.start()
        XCTAssertEqual(a.enrollment.state, .pairing)
        await a.enrollment.cancel()
        XCTAssertEqual(a.enrollment.state, .idle)
    }

    /// Another member leaves after the consent. The Add waits for the Rotate that the Leave asks for, and goes by itself then.
    func testALeaveBetweenTheConsentAndTheAdd() async throws {
        let (a, b) = try await pair(.member, others: ["C"]), c = macs[1], result = try await confirm(a, b)
        try await c.coordinator.refresh()
        try await c.leave()
        try await take(a)
        try await until("it waits for the Rotate") { a.enrollment.state == .adding("B", waitingFor: .library(.leavePending)) }
        XCTAssertEqual(adds(in: result.libraryID).count, 1, "C's own")
        a.mac.clock.advance(by: 10 * 60)
        a.devices.screenDidUnlockOrWake()
        try await assertItIsAdded(a, b, result)
        XCTAssertEqual(a.prompts, 1)
    }

    /// Another member fills the last place after the consent, or its head speaks against this Mac's chain. Nothing is signed.
    func testWhatHoldsTheAddBack() async throws {
        let cases: [(SyncAddRefusal, [String], (SyncTestMac) async throws -> Void)] = [
            (.full, ["C", "D", "E", "F", "G", "H"], { c in _ = try await c.add(try self.mac("I")) }),
            (.frozen, ["C"], { c in self.insert(try await c.head(digest: Mac.digest("synthetic"))) }),
        ]
        for (refusal, others, prepare) in cases {
            let (a, b) = try await pair(.member, others: others), c = macs[1], result = try await confirm(a, b)
            try await c.coordinator.refresh()
            try await prepare(c)
            let signed = a.mac.identity.approvals, before = adds(in: result.libraryID)
            try await take(a)
            try await until("it waits: \(refusal)") { a.enrollment.state == .adding("B", waitingFor: .library(refusal)) }
            XCTAssertEqual(a.mac.identity.approvals, signed, "\(refusal)")
            XCTAssertEqual(adds(in: result.libraryID), before, "\(refusal)")
            await a.enrollment.cancel()
            try await assertItEnds(a, .notAdded("B"), "\(refusal)")
        }
    }

    func testAMemberIsNotAddedAgain() async throws {
        let (a, _) = try await pair(.member, others: ["C"]), c = macs[1]
        let services = services(on: c)
        await services.launch()
        await assertThrows(SyncAddRefusal.alreadyMember) { try await self.confirm(a, services) }
        XCTAssertEqual(a.prompts, 0)
        await a.enrollment.cancel()
    }

    /// Another member's statement takes the place under the Add, which is signed anew after it and holds the new epoch.
    func testATipThatMovesUnderTheAdd() async throws {
        let (a, b) = try await pair(.member, others: ["C"]), c = macs[1], result = try await confirm(a, b), isOver = Flag()
        try await c.coordinator.refresh()
        a.log.onSend { batch in
            guard batch.isAdd, !isOver.raise() else { return nil }
            do { _ = try await c.rotate() } catch { XCTFail("\(error)") }
            return nil
        }
        try await take(a)
        try await assertItIsAdded(a, b, result)
        XCTAssertEqual(adds(in: result.libraryID).count, 2, "C's and B's")
        let epochs = try await b.sync.withCoordinator { await $0.pass?.keyring.epochKeys.keys.sorted() }
        XCTAssertEqual(epochs, [1, 2])
        XCTAssertEqual(a.prompts, 1)
    }

    /// What has changed since the link was shown refuses the Mac before the system asks, and leaves the session open.
    func testAConsentThatIsRefusedAsksNobody() async throws {
        let (a, b) = try await pair(.member, others: ["C"]), c = macs[1]
        await a.enrollment.start()
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing))
        let code = try await pairing.exchangeToCodes()
        await assertThrows(DeviceMessengerError.codeRequired) { try await a.enrollment.consent(allowRemote: true) }
        try await a.enrollment.pairing?.enterCode(code.formatted)
        try await c.coordinator.refresh()
        insert(try await c.head(digest: Mac.digest("synthetic")))
        a.devices.screenDidUnlockOrWake()
        try await until("A is frozen") { a.status?.freeze != nil }
        await assertThrows(SyncAddRefusal.frozen) { try await a.enrollment.consent(allowRemote: true) }
        XCTAssertEqual(a.prompts, 0)
        insert(try await c.head())
        a.devices.screenDidUnlockOrWake()
        try await until("it is over") { a.status?.freeze == nil }

        a.script.authenticationResults = [.cancelled]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await a.enrollment.consent(allowRemote: true) }
        XCTAssertEqual(a.enrollment.state, .pairing, "the person can consent again")
        try await a.enrollment.consent(allowRemote: true)
        XCTAssertEqual(a.prompts, 2)
        guard case .showingMemberCode = a.enrollment.pairing?.phase else { return XCTFail("code 2 is shown") }
        await pairing.joinerSide.cancel()
        try await until("the other Mac has cancelled") {
            await a.enrollment.pairing?.tick()
            return a.enrollment.state == .sessionEnded(.cancelledByPeer)
        }
        XCTAssertNil(try a.mac.vault.syncEnrollment())
    }

    // MARK: What is stored

    func testAnEnrollmentThatDoesNotOpen() async throws {
        let (a, _, _) = try await stopped(stops[4], .member)
        await a.quit()
        try a.mac.vault.store.writeSyncTables { try $0.setState(.enrollment, Data("synthetic".utf8)) }
        await a.launch()
        try await until("it is said") { a.enrollment.state == .unreadable }
        await a.enrollment.start()
        XCTAssertEqual(a.enrollment.state, .refused(.enrollment(.unreadable)))
    }

    /// The identity is reset while the Add waits, and the enrollment goes with the membership.
    func testAnEnrollmentEndsWithTheMembership() async throws {
        let (a, _, _) = try await stopped(stops[4], .member)
        a.devices.identityBecameUnusable()
        let isReset = await a.devices.resetIdentity()
        XCTAssertTrue(isReset)
        try await until("nothing is left") { a.enrollment.state == .idle }
        XCTAssertNil(try a.mac.vault.syncEnrollment())
    }
}
