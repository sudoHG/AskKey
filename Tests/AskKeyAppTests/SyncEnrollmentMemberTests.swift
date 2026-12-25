import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Adding another Mac from this one, from the link to the Add (credential-sync spec → Enrollment pairing; State machines →
/// Founding and adding a Mac). Whatever stops it leaves an enrollment that goes on or ends, and never a second Add.
final class SyncEnrollmentMemberTests: SyncEnrollmentMemberTestCase {
    /// One system authentication, one Add, and this Mac's head after it.
    func testAMacIsAdded() async throws {
        for side in Side.allCases {
            let (a, b) = try await pair(side), result = try await confirm(a, b), name = side.rawValue
            XCTAssertEqual(a.script.authenticationReasons, ["add a Mac to sync"], name)
            XCTAssertNil(try a.mac.vault.syncEnrollment(), "nothing is stored before the other Mac has confirmed")
            if side == .founder { XCTAssertNil(try a.mac.vault.syncBinding(), "nor of a library") }
            try await take(a)
            XCTAssertEqual(a.enrollment.state, .adding("B", waitingFor: nil), name)
            XCTAssertNotNil(try a.mac.vault.syncEnrollment(), name)
            XCTAssertEqual(inbox.records(in: a.mac.card.deviceID).filter { $0.kind == Int64(MessageKind.pairingConfirmation.rawValue) }, [],
                           "the confirmation has left the inbox: \(name)")
            try await assertItIsAdded(a, b, result, name)
            XCTAssertEqual(a.prompts, 1, name)
            XCTAssertEqual(a.approvals, side == .founder ? 2 : 1, "the Found and the Add: \(name)")
            XCTAssertEqual(a.log.count(.made), 1, "one coordinator: \(name)")
            let binding = try XCTUnwrap(a.mac.vault.syncBinding())
            XCTAssertEqual(binding.libraryID, result.libraryID.rawValue, name)
            XCTAssertEqual(binding.offersRecoveryKey, side == .founder ? true : nil, name)
            a.enrollment.dismiss()
            XCTAssertEqual(a.enrollment.state, .idle, name)
        }
    }

    func testTheAnswerToUseAllowIsTheFounders() async throws {
        for allowRemote in [true, false] {
            let (a, b) = try await pair(.founder), result = try await confirm(a, b, allowRemote: allowRemote)
            try await take(a)
            try await assertItIsAdded(a, b, result)
            XCTAssertEqual(try a.mac.vault.syncAllowRemote(libraryID: result.libraryID), allowRemote ? .on : .off)
        }
    }

    // MARK: Stops

    /// Where the way from the confirmation to the Add stops once.
    struct Stop {
        let name: String
        var sides = Side.allCases
        /// Whether something is signed by then, whether the library is there, and whether the Add is in CloudKit.
        var isSigned = true, isFounded = false, isAdded = false
        /// Whether A is a member by then, so that every fetch tries again while the consent stands.
        var goesOnByItself = false
        var stopsTheFounding: Bool { !goesOnByItself }
        let prepare: (SyncServicesMac) -> Void
    }

    private static func losing(_ which: @escaping @Sendable (SyncOutboundBatch) -> Bool, saved: Bool) -> (SyncServicesMac) -> Void {
        { $0.stop(at: which, saved: saved) }
    }

    var stops: [Stop] {
        [
            Stop(name: "before the zone", sides: [.founder], isSigned: false) { a in
                a.prepare { $0.failNext(.createZone, with: .other) }
            },
            Stop(name: "the zone's answer is lost", sides: [.founder], isSigned: false) { a in
                a.prepare { $0.failNext(.createZone, with: .other, after: 1) }
            },
            Stop(name: "the Found is not saved", sides: [.founder], prepare: Self.losing({ $0.isFound }, saved: false)),
            Stop(name: "the Found's answer is lost", sides: [.founder], isFounded: true, prepare: Self.losing({ $0.isFound }, saved: true)),
            Stop(name: "the Add is not saved", isFounded: true, goesOnByItself: true, prepare: Self.losing({ $0.isAdd }, saved: false)),
            Stop(name: "the Add's answer is lost", isFounded: true, isAdded: true, goesOnByItself: true,
                 prepare: Self.losing({ $0.isAdd }, saved: true)),
        ]
    }

    /// A's enrollment waits at `stop`, with nothing running. Nothing goes on before `letGo`.
    func stopped(_ stop: Stop, _ side: Side, others: [String] = []) async throws -> (a: SyncServicesMac, b: SyncServicesMac, SyncEnrollmentResult) {
        let (a, b) = try await pair(side, others: others), result = try await confirm(a, b), name = "\(stop.name), \(side.rawValue)"
        stop.prepare(a)
        try await take(a)
        try await quiet(a, "it stops: \(name)") { a.enrollment.state == .adding("B", waitingFor: .failed(.other)) }
        XCTAssertEqual(try a.mac.vault.syncEnrollment()?.isClosed, false, name)
        XCTAssertEqual(try a.mac.stored != nil, stop.isSigned, name)
        XCTAssertEqual(try a.mac.vault.syncBinding()?.isMember, side == .member || stop.goesOnByItself, name)
        XCTAssertEqual(adds(in: result.libraryID).count, others.count + (stop.isAdded ? 1 : 0), name)
        XCTAssertEqual(a.prompts, 1, name)
        return (a, b, result)
    }

    /// At once, with the consent that stands, and after a relaunch, with a new one only if something has still to be signed or
    /// sent.
    func testItGoesOnFromEveryStop() async throws {
        for stop in stops {
            for side in stop.sides {
                for relaunches in [false, true] {
                    let (a, b, result) = try await stopped(stop, side), name = "\(stop.name), \(side.rawValue), relaunched: \(relaunches)"
                    if relaunches {
                        try await relaunch(a)
                        if !stop.isAdded || side == .founder && !stop.isFounded {
                            try await until("the person has to go on: \(name)") {
                                a.enrollment.state == .adding("B", waitingFor: .needsConsent)
                            }
                            XCTAssertEqual(a.prompts, 1, "nobody is asked by itself: \(name)")
                        }
                    }
                    a.letGo()
                    await a.enrollment.resume()
                    try await assertItIsAdded(a, b, result, name)
                    XCTAssertEqual(a.prompts, relaunches && !stop.isAdded ? 2 : 1, name)
                }
            }
        }
    }

    /// A fetch that ends tries again, or finds that the Add is there.
    func testAFetchGoesOnWithIt() async throws {
        for stop in stops where stop.goesOnByItself {
            for side in stop.sides {
                let (a, b, result) = try await stopped(stop, side)
                a.letGo()
                a.devices.screenDidUnlockOrWake()
                try await assertItIsAdded(a, b, result, "\(stop.name), \(side.rawValue)")
                XCTAssertEqual(a.prompts, 1)
            }
        }
    }

    /// The person cancels right before the confirmation is stored, or right after. The other Mac is told if and only if nothing
    /// was stored, because it takes a cancellation for exactly that.
    func testACancelAroundTheConfirmation() async throws {
        for (waits, isAfter) in [(false, false), (true, false), (false, true), (true, true)] {
            let (a, b) = try await pair(.member), result = try await confirm(a, b), name = "waits: \(waits), after: \(isAfter)"
            let pairing = try XCTUnwrap(a.enrollment.pairing), sent = inbox.sentEnvelopes.count
            var cancel: Task<Void, Never>?
            let cancels: @MainActor () async -> Void = {
                cancel = Task { await a.enrollment.cancel() }
                if waits { await cancel?.value } else { await Task.yield() }
            }
            try await pairing.perform { messenger, _, _ in
                await messenger.aroundConfirmation(before: isAfter ? {} : cancels, after: isAfter ? cancels : {})
            }
            await pairing.tick()
            await cancel?.value
            await pairing.cancel()
            await pairing.tick()
            XCTAssertNil(a.enrollment.pairing, name)
            let told = inbox.sentEnvelopes.dropFirst(sent).map(\.kind)
            if isAfter {
                XCTAssertEqual(told, [], name)
                try await until("it ends: \(name)") { a.enrollment.state == .notAdded("B") || a.enrollment.offersRemoval }
                XCTAssertEqual(adds(in: result.libraryID).count, a.enrollment.offersRemoval ? 1 : 0, name)
            } else {
                XCTAssertEqual(told, [Int64(MessageKind.pairingCancellation.rawValue)], name)
                XCTAssertEqual(a.enrollment.state, .idle, name)
                await settle(a)
                XCTAssertEqual(adds(in: result.libraryID), [], name)
            }
            XCTAssertNil(try a.mac.vault.syncEnrollment(), name)
        }
    }

    /// The other Mac never hears of an enrollment whose confirmation was not stored: the QR secret goes with the process.
    func testARelaunchBeforeTheConfirmationIsStored() async throws {
        for side in Side.allCases {
            let (a, b) = try await pair(side)
            try await confirm(a, b)
            try await relaunch(a)
            await a.devices.refresh()
            await settle(a)
            XCTAssertEqual(a.enrollment.state, .idle)
            XCTAssertNil(try a.mac.vault.syncEnrollment())
            XCTAssertEqual(try a.mac.vault.syncBinding() == nil, side == .founder)
            // Another one can begin.
            let other = try await confirm(a, try await idle("C"))
            try await take(a)
            try await until("the Add is there") { if case .added = a.enrollment.state { true } else { false } }
            XCTAssertEqual(adds(in: other.libraryID).count, 1)
        }
    }

    /// The new Mac takes the library to be what the head lists that its Add names. So no head of the Mac that founds goes
    /// before CloudKit has every credential, also not before the one whose body takes long.
    func testANewLibraryIsUploadedBeforeItsHead() async throws {
        let (a, b) = try await pair(.founder), names = ["SYNTHETIC-A", "SYNTHETIC-ONE", "SYNTHETIC-TWO", "SYNTHETIC-LARGE"]
        for name in names.dropFirst() {
            let value = name == "SYNTHETIC-LARGE" ? large() : "synthetic-value"
            _ = try a.mac.vault.createTextCredential(.init(name: name, value: value), using: .accepted)
        }
        let result = try await confirm(a, b)
        try await take(a)
        try await assertItIsAdded(a, b, result)
        let items = Set(try names.map { try a.mac.item($0) }), saves = a.log.saves
        let first = try XCTUnwrap(saves.firstIndex { $0.recordType == .head }), before = saves[..<first].filter { $0.recordType == .item }
        XCTAssertEqual(before.count, names.count)
        XCTAssertEqual(Set(before), Set(items.map(SyncRecordName.item)))
        // And the Add before any of them.
        let start = try XCTUnwrap(saves.firstIndex { $0.recordType == .item })
        XCTAssertEqual(saves[..<start].count { $0.text.hasPrefix("s_") }, 2)
        XCTAssertEqual(try listed(a), items)
    }

    /// What A's last head lists.
    private func listed(_ a: SyncServicesMac) throws -> Set<SyncID> {
        Set(try XCTUnwrap(a.mac.keptHead(a.mac.admission)).versions.map(\.itemID))
    }

    /// While the Mac that founds has a credential whose upload times out each time, the Add does not wait for it at all, and
    /// the head only for the first try.
    func testALargeUploadThatTimesOutHoldsNothingUp() async throws {
        let (a, b) = try await pair(.founder), hasTimedOut = Flag()
        _ = try a.mac.vault.createTextCredential(.init(name: "SYNTHETIC-LARGE", value: large()), using: .accepted)
        let result = try await confirm(a, b)
        a.log.onSend { batch in
            guard batch.saves.contains(where: { SyncSealing.usesAsset(sealedCount: $0.body.count) }) else { return nil }
            _ = hasTimedOut.raise()
            return .init(error: .timedOut, isSaved: false)
        }
        try await take(a)
        try await assertItIsAdded(a, b, result)
        XCTAssertTrue(hasTimedOut.isRaised)
        XCTAssertEqual(try listed(a), [try a.mac.item("SYNTHETIC-A")])
        XCTAssertFalse(try a.mac.isIdle, "it still waits")
        XCTAssertEqual(a.prompts, 1)
    }

    /// A new library syncs once nothing of its Add runs any more, also if that has failed, or if the person has cancelled.
    func testALibraryWhoseAddDoesNotGetThrough() async throws {
        for cancels in [false, true] {
            let (a, b) = try await pair(.founder), result = try await confirm(a, b), name = "cancelled: \(cancels)"
            if cancels {
                let hold = try await takeAndHoldTheAdd(a, at: .request), cancel = Task { await a.enrollment.cancel() }
                try await until("it is stored") { try a.mac.vault.syncEnrollment()?.isClosed == true }
                await hold.release()
                await cancel.value
            } else {
                a.log.onSend { $0.isAdd ? .init(error: .other, isSaved: false) : nil }
                try await take(a)
            }
            try await until("A syncs: \(name)") {
                if case .running(let status?) = a.state, status.hasFetched, try a.mac.isIdle { true } else { false }
            }
            XCTAssertEqual(server.records(in: result.libraryID).count { $0.name.hasPrefix("i_") }, 1, name)
            XCTAssertEqual(adds(in: result.libraryID).count, 0, name)
        }
    }

    /// Whoever hears of the Add first, the enrollment ends with it.
    func testAnAddThatIsToldToAnotherCaller() async throws {
        let (a, b, result) = try await stopped(stops.last!, .member)
        let told = try await a.sync.withCoordinator { try await $0.finishAppend() }
        XCTAssertNotNil(told)
        try await quiet(a, "it was told")
        a.letGo()
        a.devices.screenDidUnlockOrWake()
        try await assertItIsAdded(a, b, result)
        let again = try await a.sync.withCoordinator { try await $0.finishAppend() }
        XCTAssertNil(again, "nobody is told a second time")
    }

    /// Every member can read the enrollment's tag, so an Add of another one that repeats it is not this one's.
    func testAnotherMembersAddWithTheTag() async throws {
        let (a, b) = try await pair(.member, others: ["C"]), c = macs[1], other = try mac("D").member, result = try await confirm(a, b)
        try await c.coordinator.refresh()
        // The draft wants the transcript that the tag comes from. Nobody opens the envelope.
        let tag = result.enrollmentTag, transcript = result.transcript
        try await c.coordinator.append(approvedBy: try await c.grant(.add(other, enrollmentTag: tag))) { pass in
            SyncChainDraft(body: .add(other, enrollmentTag: tag, enrollerHeadCounter: 1), epochKeys: pass.keyring.epochKeys,
                           transcript: transcript)
        }
        try await take(a)
        try await assertItIsAdded(a, b, result)
        XCTAssertEqual(adds(in: result.libraryID).count, 3)
    }

    /// What was signed could not be stored. The consent signs nothing else for that place on the chain, so the person is asked
    /// again, in the same management session.
    func testAStatementThatCannotBeStored() async throws {
        for side in Side.allCases {
            let (a, b) = try await pair(side), result = try await confirm(a, b)
            try a.mac.write("""
            CREATE TEMP TRIGGER refuse BEFORE INSERT ON sync_outbound WHEN substr(NEW.record_name, 1, 2) = 's_'
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
            try await take(a)
            try await until("it cannot be stored") { if case .adding("B", .some) = a.enrollment.state { true } else { false } }
            await settle(a)
            XCTAssertEqual(a.approvals, 1, side.rawValue)
            XCTAssertNil(try a.mac.stored, side.rawValue)
            try a.mac.write("DROP TRIGGER refuse")
            await a.enrollment.resume()
            try await assertItIsAdded(a, b, result, side.rawValue)
            XCTAssertEqual(a.prompts, 2, side.rawValue)
        }
    }

    /// Opening the library again for management replaces its connection. A read that meets that says nothing about the
    /// enrollment, and the consent stands.
    func testAnUnlockLeavesTheEnrollment() async throws {
        let (a, b, result) = try await stopped(stops[4], .member), vault = a.mac.vault, isDone = Flag()
        let unlocks = Task.detached {
            defer { _ = isDone.raise() }
            for _ in 0..<40 { try vault.unlock() }
        }
        while !isDone.isRaised {
            a.devices.updateSync()
            await Task.yield()
        }
        try await unlocks.value
        await settle(a)
        a.letGo()
        await a.enrollment.resume()
        try await assertItIsAdded(a, b, result)
        XCTAssertEqual(a.prompts, 1)
    }

    /// The same for certain: the read and its second try both fail. The enrollment is as it was, with its consent.
    func testAReadThatFailsTwiceSaysNothing() async throws {
        let (a, b, result) = try await stopped(stops[4], .member)
        try a.mac.execute("ALTER TABLE sync_state RENAME TO synthetic")
        XCTAssertThrowsError(try a.mac.vault.syncEnrollment()) { XCTAssertFalse($0 is SyncStorageError || $0 is VaultError, "\($0)") }
        await a.sync.onCompare?()
        try a.mac.execute("ALTER TABLE synthetic RENAME TO sync_state")
        XCTAssertEqual(a.enrollment.state, .adding("B", waitingFor: .failed(.other)))
        a.letGo()
        await a.enrollment.resume()
        try await assertItIsAdded(a, b, result)
        XCTAssertEqual(a.prompts, 1)
    }

    /// The gate closes while the Add is on its way, and opens for the library's account again.
    func testAnAccountChangeWhileTheAddIsSent() async throws {
        for side in Side.allCases {
            let (a, b) = try await pair(side), result = try await confirm(a, b)
            _ = try await takeAndHoldTheAdd(a, at: .request)
            a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            a.mac.backend.signalAccountChange()
            try await until("it has stopped") { a.state == .waiting(.accountChanged) }
            await settle(a)
            let rows = try a.mac.rows()
            await a.enrollment.resume()
            XCTAssertEqual(a.enrollment.state, .adding("B", waitingFor: .unavailable(.waiting(.accountChanged))), side.rawValue)
            XCTAssertEqual(try a.mac.rows(), rows, "nothing is written: \(side.rawValue)")
            XCTAssertEqual(adds(in: result.libraryID), [], side.rawValue)

            a.mac.backend.accountState = .available(userRecordName: Mac.account)
            await a.devices.accountMayHaveChanged()
            try await assertItIsAdded(a, b, result, side.rawValue)
            XCTAssertEqual(a.prompts, 1, "the consent stands: \(side.rawValue)")
        }
    }
}

private extension DeviceMessenger {
    /// Runs `before` and `after` around what the member does with the verified confirmation.
    func aroundConfirmation(before: @escaping @MainActor () async -> Void, after: @escaping @MainActor () async -> Void) {
        guard let original = syncEnrollment?.onConfirmation else { return }
        syncEnrollment?.onConfirmation = {
            await before()
            try await original($0)
            await after()
        }
    }
}

extension SyncEnrollmentMember {
    var offersRemoval: Bool { if case .added(let mac) = state { mac.offersRemoval } else { false } }
}

/// Raised once. `raise` says whether it was already.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isRaised: Bool { lock.withLock { raised } }
    func raise() -> Bool {
        lock.withLock {
            defer { raised = true }
            return raised
        }
    }
}
