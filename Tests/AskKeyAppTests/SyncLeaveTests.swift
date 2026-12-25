import AskKeyDevicesTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Leaving with a Leave (credential-sync spec → Removal, leaving, erase and reset). C runs the App's device services over a
/// fake backend, and the others their coordinators, all on one in-memory server. What stops a Leave is in
/// `SyncLeaveTests+Stops.swift`, and an end on this Mac only in `SyncLeaveTests+ThisMacOnly.swift`. Synthetic values only.
final class SyncLeaveTests: SyncServicesTestCase {
    func leaving(_ c: SyncServicesMac) throws -> SyncLeaving { try XCTUnwrap(c.devices.syncLeaving) }

    /// A, B and C with a credential each, and C's services.
    func launched() async throws -> (c: SyncServicesMac, others: [Mac]) {
        let macs = try await synced(["A", "B", "C"])
        return (try await launch(on: macs[2]), Array(macs[..<2]))
    }

    static let shared = withC("synthetic-value")

    /// What all three have, with this value in C's credential.
    static func withC(_ value: String) -> [String] {
        ["SYNTHETIC-A = synthetic-value, ask", "SYNTHETIC-B = synthetic-value, ask", "SYNTHETIC-C = \(value), ask"]
    }

    func assertOnePrompt(_ c: SyncServicesMac, _ message: String = "", line: UInt = #line) { assertPrompts(1, c, message, line: line) }

    func assertPrompts(_ count: Int, _ c: SyncServicesMac, _ message: String = "", line: UInt = #line) {
        let reason = ManagementAuthenticationAction.leaveSync.reasonKey
        XCTAssertEqual(c.script.authenticationReasons, .init(repeating: reason, count: count), message, line: line)
    }

    /// C has left by its own Leave, and says so. It keeps `own`, and what sync knew about it. The others have `theirs`, which
    /// is what the head that the Leave names lists, and hold nothing back.
    func assertItHasLeft(_ c: SyncServicesMac, _ others: [Mac], own: [String]? = nil, theirs: [String]? = nil, prompts: Int = 1,
                         _ message: String = "", line: UInt = #line) async throws {
        try await until("it has left: \(message)", line: line) { try leaving(c).state == .left && c.state == .ended(.left) }
        XCTAssertEqual(try c.mac.credentials, own ?? Self.shared, message, line: line)
        XCTAssertNil(try c.mac.stored, message, line: line)
        let admission = try c.mac.admission, sends = c.log.count(.send)
        for _ in 0..<2 { for mac in others { try await mac.sync() } }
        for mac in others {
            let chain = try await mac.pass.chain, leave = chain.path.last { $0.kind == .leave && $0.signer == admission }
            XCTAssertFalse(chain.state.isMember(admission), message, line: line)
            XCTAssertEqual(chain.tip.kind, .rotate, message, line: line)
            guard case .leave(.leaveSync, let named?)? = leave?.body else { return XCTFail("no head is named: \(message)", line: line) }
            let head = try XCTUnwrap(mac.keptHead(admission), message, line: line)
            XCTAssertEqual(named, .init(counter: head.counter, digest: head.digest), message, line: line)
            XCTAssertEqual(try mac.credentials, theirs ?? Self.shared, "\(mac.name) \(message)", line: line)
            XCTAssertEqual(try mac.vault.syncHolds(), [], "\(mac.name) \(message)", line: line)
        }
        try await assertSame(others)
        c.devices.screenDidUnlockOrWake()
        await settle(c)
        XCTAssertEqual(c.log.count(.send), sends, "it sends nothing more: \(message)", line: line)
        assertPrompts(prompts, c, message, line: line)
    }

    /// Waits until C says what CloudKit has not confirmed.
    func unconfirmed(_ c: SyncServicesMac, _ names: [String], _ message: String = "", line: UInt = #line) async throws {
        let ids = try c.mac.vault.listTextCredentials().filter { names.contains($0.name) }.map(\.id).sorted()
        try await until("it names them: \(message)", line: line) {
            try leaving(c).state == .sending(SyncUnconfirmed(credentials: ids, count: ids.count))
        }
    }

    // MARK: The way it goes

    /// Nothing is left to send, so it leaves at once.
    func testALeave() async throws {
        let (c, others) = try await launched(), leaving = try leaving(c), kept = try c.mac.keptRows
        XCTAssertEqual(leaving.way, .leave)
        let review = await leaving.review()
        XCTAssertEqual(review, SyncLeaveReview(way: .leave, leavesEntry: true, lastMember: nil))
        try await leaving.begin()
        try await assertItHasLeft(c, others)
        XCTAssertEqual(try c.mac.keptRows, kept)
        leaving.dismiss()
        XCTAssertEqual(leaving.state, .idle)
        XCTAssertEqual(leaving.way, .refused(.unavailable(.ended(.left))))
    }

    /// A change waits for its answer. It is named, and once CloudKit has it the Leave goes by itself.
    func testAChangeOnItsWay() async throws {
        let (c, others) = try await launched(), hold = c.hold(.send, at: .request)
        try c.mac.create("SYNTHETIC-NEW")
        await hold.reached()
        try await leaving(c).begin()
        try await unconfirmed(c, ["SYNTHETIC-NEW"])
        // Nothing has stopped it, so there is no reason to end it on this Mac alone.
        try await leaving(c).endOnThisMac()
        XCTAssertEqual(try c.mac.vault.syncBinding()?.isMember, true)
        await hold.release()
        let all = Self.shared + ["SYNTHETIC-NEW = synthetic-value, ask"]
        try await assertItHasLeft(c, others, own: all, theirs: all)
    }

    /// An upload that does not end. The person leaves without it, which ends it, and it stays on this Mac only.
    func testAnUploadThatDoesNotEnd() async throws {
        let (c, others) = try await launched(), hold = c.hold(.send, at: .request)
        try c.mac.change("SYNTHETIC-C", to: large())
        await hold.reached()
        let leaving = try leaving(c)
        try await leaving.begin()
        try await unconfirmed(c, ["SYNTHETIC-C"])
        leaving.leaveWithoutUnsent()
        try await assertItHasLeft(c, others, own: Self.withC(large()))
    }

    /// CloudKit refuses a change for good. The person leaves without it, or takes it back, and then it goes by itself.
    func testAChangeThatIsNotSynced() async throws {
        for takesItBack in [false, true] {
            try await closeServices()
            try await startOver()
            let (c, others) = try await launched(), leaving = try leaving(c)
            c.log.onSend { $0.hasItem ? .init(error: .tooLarge, isSaved: false) : nil }
            try c.mac.change("SYNTHETIC-C", to: "synthetic-large")
            try await until("it is not synced") { c.status?.notSynced.count == 1 }
            try await leaving.begin()
            try await unconfirmed(c, ["SYNTHETIC-C"])
            await settle(c)
            XCTAssertNotEqual(leaving.state, .left)
            c.log.onSend(nil)
            if takesItBack {
                try c.mac.change("SYNTHETIC-C", to: "synthetic-small")
                let all = Self.withC("synthetic-small")
                try await assertItHasLeft(c, others, own: all, theirs: all, "taken back")
            } else {
                leaving.leaveWithoutUnsent()
                try await assertItHasLeft(c, others, own: Self.withC("synthetic-large"), "without it")
            }
        }
    }

    /// The last look is before the head is made. What the person changes after that stays on this Mac, and the Leave goes.
    func testAnEditAfterTheFinalHead() async throws {
        let (c, others) = try await launched(), mac = c.mac
        c.log.onSend { batch in
            guard batch.hasStatement else { return nil }
            await MainActor.run {
                do { try mac.change("SYNTHETIC-C", to: "synthetic-late") } catch { XCTFail("\(error)") }
            }
            return nil
        }
        try await leaving(c).begin()
        try await assertItHasLeft(c, others, own: Self.withC("synthetic-late"))
    }

    /// Something was changed while the head was still to be made: it goes first.
    func testAnEditBeforeTheFinalHead() async throws {
        // The first fetch is the schedule's, the second the Leave's own, and the third the last one before the head.
        for count in [2, 3] {
            try await closeServices()
            try await startOver()
            let (c, others) = try await launched(), mac = c.mac
            var hold = c.hold(.fetch)
            try await leaving(c).begin()
            await hold.reached()
            for _ in 1..<count {
                let next = c.hold(.fetch)
                await hold.release()
                await next.reached()
                hold = next
            }
            try mac.change("SYNTHETIC-C", to: "synthetic-edit")
            await hold.release()
            let all = Self.withC("synthetic-edit")
            try await assertItHasLeft(c, others, own: all, theirs: all, "fetch \(count)")
        }
    }

    // MARK: Time

    /// The upload takes longer than the Vault's own management session, which ends after five minutes without a call. The flow
    /// keeps that one open, and the window's timer too, until it has ended.
    func testAnUploadLongerThanTheSession() async throws {
        let (c, others) = try await launched(), hold = c.hold(.send, at: .request)
        let session = c.mac.vault.managementSessionID
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        try c.mac.create("SYNTHETIC-NEW")
        await hold.reached()
        try await leaving(c).begin()
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
        for _ in 0..<8 { try await passAMinute(c) }
        XCTAssertEqual(c.mac.vault.managementSessionID, session)
        await hold.release()
        let all = Self.shared + ["SYNTHETIC-NEW = synthetic-value, ask"]
        try await assertItHasLeft(c, others, own: all, theirs: all)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
    }

    private func passAMinute(_ c: SyncServicesMac) async throws {
        try await until("the flow waits") { c.mac.clock.nextWake.map { $0 > c.mac.clock.now() } == true }
        c.mac.vaultLead.withLock { $0 += 60 }
        c.mac.clock.advance(by: 60)
        for _ in 0..<50 { await Task.yield() }
    }

    /// CloudKit has confirmed nothing for ten minutes, so the flow keeps the session open no longer. It goes on while the session
    /// lasts, and holds it again as soon as something moves.
    func testAnUploadThatDoesNotMove() async throws {
        let (c, others) = try await launched(), hold = c.hold(.send, at: .request), leaving = try leaving(c)
        try c.mac.create("SYNTHETIC-NEW")
        await hold.reached()
        try await leaving.begin()
        try await unconfirmed(c, ["SYNTHETIC-NEW"])
        for _ in 0..<8 { try await passAMinute(c) }
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
        for _ in 0..<4 where SessionPolicy.isIdleExpiryHeld { try await passAMinute(c) }
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        guard case .sending = leaving.state else { return XCTFail("\(leaving.state)") }
        let hasStatement = expectation(description: "the Leave is out")
        c.log.onSend { batch in
            guard batch.hasStatement else { return nil }
            let isHeld = await MainActor.run { SessionPolicy.isIdleExpiryHeld }
            XCTAssertTrue(isHeld)
            hasStatement.fulfill()
            return nil
        }
        await hold.release()
        await fulfillment(of: [hasStatement], timeout: 20)
        let all = Self.shared + ["SYNTHETIC-NEW = synthetic-value, ask"]
        try await assertItHasLeft(c, others, own: all, theirs: all)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
    }

    // MARK: Others

    /// Another member's Leave waits for its Rotate. That one goes first, at once, and then this Mac's head and Leave.
    func testTwoMacsLeaveAtOnce() async throws {
        for isKnown in [true, false] {
            try await closeServices()
            try await startOver()
            let (c, others) = try await launched(), b = others[1]
            // It names a head that nobody has, so its Rotate would wait for ten minutes.
            if !isKnown { server.withhold(from: "C") { $0.hasPrefix("s_") || $0 == SyncRecordName.tip.text } }
            let leave = try await b.leave(naming: b.signedHead(1_000))
            c.devices.screenDidUnlockOrWake()
            if isKnown {
                try await until("the Leave is here") { try await self.chain(c).state.pendingLeaves == [leave.digest] }
            } else {
                await settle(c)
                server.release(to: "C")
            }
            try await leaving(c).begin()
            try await assertItHasLeft(c, [others[0]], "known: \(isKnown)")
            let kinds = try await others[0].pass.chain.path.map(\.kind)
            XCTAssertEqual(kinds, [.found, .add, .add, .leave, .rotate, .leave, .rotate])
        }
    }

    /// A Leave that comes after the head was saved changes nothing: this one follows it.
    func testAnotherLeaveAfterTheHead() async throws {
        let (c, others) = try await launched(), b = others[1], isFirst = OSAllocatedUnfairLock(initialState: true)
        c.log.onSend { batch in
            guard batch.hasStatement, isFirst.withLock({ let first = $0; $0 = false; return first }) else { return nil }
            _ = try? await b.leave()
            return nil
        }
        try await leaving(c).begin()
        try await assertItHasLeft(c, [others[0]])
        let kinds = try await others[0].pass.chain.path.map(\.kind)
        XCTAssertEqual(kinds, [.found, .add, .add, .leave, .leave, .rotate])
    }

    /// Two members: whoever stays is the last one, and hears beforehand whether it will have a recovery key.
    func testTheLastMember() async throws {
        for (setter, expected) in [(nil, .withoutRecoveryKey), (0, .withRecoveryKey), (1, .withoutRecoveryKey)] as [(Int?, SyncLastMember)] {
            try await closeServices()
            try await startOver()
            let macs = try await synced(["A", "C"]), name = "\(String(describing: setter))"
            if let setter { try await macs[setter].changeKey(.set) }
            let c = try await launch(on: macs[1]), review = try await leaving(c).review()
            XCTAssertEqual(review.lastMember, expected, name)
            try await leaving(c).begin()
            try await until("it has left: \(name)") { try leaving(c).state == .left }
            try await macs[0].sync()
            let state = try await macs[0].pass.chain.state
            XCTAssertEqual(state.members.map(\.digest), [try macs[0].admission], name)
            XCTAssertEqual(state.recoveryKey != nil, expected == .withRecoveryKey, name)
        }
    }

    /// The only member leaves nobody behind. No Rotate follows, and a key that it has set stays set for a restore.
    func testTheOnlyMember() async throws {
        for hasKey in [false, true] {
            try await closeServices()
            try await startOver()
            let mac = try await synced(["A"])[0], name = "key: \(hasKey)"
            if hasKey { try await mac.changeKey(.set) }
            let a = try await launch(on: mac), review = try await leaving(a).review(), before = try await chain(a)
            XCTAssertEqual(review, SyncLeaveReview(way: .leave, leavesEntry: false, lastMember: nil), name)
            let coordinator = try XCTUnwrap(a.sync.running?.coordinator)
            try await leaving(a).begin()
            try await until("it has left: \(name)") { try leaving(a).state == .left }
            let pass = await coordinator.pass, chain = try XCTUnwrap(pass?.chain)
            XCTAssertEqual(chain.state.members, [], name)
            XCTAssertEqual(chain.path.map(\.kind), before.path.map(\.kind) + [.leave], name)
            XCTAssertEqual(statements.count, chain.path.count, name)
            XCTAssertEqual(chain.state.recoveryKey?.statement, before.state.recoveryKey?.statement, name)
            XCTAssertEqual(chain.state.recoveryKey != nil, hasKey, name)
        }
    }
}
