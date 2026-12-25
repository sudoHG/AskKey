import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

extension SyncServicesMac {
    var enrollment: SyncEnrollmentMember { devices.enrollment! }
    /// What the system has asked for, in this test.
    var prompts: Int { script.authenticationReasons.count }

    /// From the first batch that `which` names on, each one like it fails, and so does every read, until `letGo`: nothing goes
    /// on by itself while the test looks. `saved`: CloudKit has it all the same.
    func stop(at which: @escaping @Sendable (SyncOutboundBatch) -> Bool, saved: Bool) {
        log.onSend { [log] batch in
            guard which(batch) else { return nil }
            log.fetchError = .other
            return .init(error: .other, isSaved: saved)
        }
    }

    func letGo() {
        log.onSend(nil)
        log.fetchError = nil
    }
}

extension SyncOutboundBatch {
    var isAdd: Bool { atomic && saves.contains { $0.enrollmentTag != nil } }
    var isFound: Bool { atomic && !isAdd && saves.contains { $0.epoch == 0 && $0.name.text.hasPrefix("s_") } }
}

/// A adds B through the App: the person's steps on A go through `SyncEnrollmentMember`, and B is the other side of the
/// pairing. A is a member of a library, or founds one with B. Synthetic values only.
@MainActor
class SyncEnrollmentMemberTestCase: SyncEnrollmentTestCase {
    /// Whether A founds the library with this enrollment.
    enum Side: String, CaseIterable { case member, founder }

    private var heldSend: InMemorySyncTransport.Hold?

    /// A and B, both launched. A has a credential, and nothing left to send. `others` are in A's library already.
    func pair(_ side: Side, others: [String] = []) async throws -> (a: SyncServicesMac, b: SyncServicesMac) {
        try await closeServices()
        try await startOver()
        let a = try mac("A")
        try a.storeIdentity()
        if side == .member {
            try await a.found()
            for name in others {
                let other = try mac(name)
                try other.storeIdentity()
                try await a.add(other)
                try await other.join(addedBy: a)
            }
        }
        _ = try a.vault.createTextCredential(.init(name: "SYNTHETIC-A", value: "synthetic-value"), using: .accepted)
        if side == .member { try await a.sync() }
        let services = services(on: a)
        await services.launch()
        if side == .member { try await rest(services, "A has synced") }
        return (services, try await idle("B"))
    }

    /// Both persons do their part, and B's confirmation waits in A's inbox.
    @discardableResult
    func confirm(_ a: SyncServicesMac, _ b: SyncServicesMac, allowRemote: Bool = true) async throws -> SyncEnrollmentResult {
        await a.enrollment.start()
        XCTAssertEqual(a.enrollment.state, .pairing)
        return try await confirmTheOpenOne(a, b, allowRemote: allowRemote)
    }

    /// The same once A shows its link.
    func confirmTheOpenOne(_ a: SyncServicesMac, _ b: SyncServicesMac, allowRemote: Bool = true) async throws -> SyncEnrollmentResult {
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing))
        return try await pairing.confirm { try await a.enrollment.consent(allowRemote: allowRemote) }
    }

    /// Waits until `condition` holds and nothing runs on A any more: between two looks, no call has been made. What A tries by
    /// itself is over then, and a trigger starts a fetch of its own.
    func quiet(_ a: SyncServicesMac, _ what: String, line: UInt = #line, where condition: () throws -> Bool = { true }) async throws {
        var calls: Int?
        try await until("\(what), and all is quiet", line: line) {
            await settle(a)
            defer { calls = a.log.events.count }
            let isResting = await a.sync.running?.schedule?.isResting ?? true
            return try isResting && calls == a.log.events.count && condition()
        }
    }

    /// A takes the confirmation, which begins the enrollment and ends the session.
    func take(_ a: SyncServicesMac, line: UInt = #line) async throws {
        await a.enrollment.pairing?.tick()
        XCTAssertNil(a.enrollment.pairing, line: line)
        XCTAssertNil(a.devices.syncPairing, line: line)
    }

    /// The same, and its Add is held before or after CloudKit has it.
    func takeAndHoldTheAdd(_ a: SyncServicesMac, at point: InMemorySyncTransport.Hold.Point, line: UInt = #line) async throws
        -> InMemorySyncTransport.Hold {
        try await takeAndHold(a, at: point, line: line) { $0.isAdd }
    }

    /// The same for the first batch that `isHeld`.
    func takeAndHold(_ a: SyncServicesMac, at point: InMemorySyncTransport.Hold.Point, line: UInt = #line,
                     _ isHeld: @escaping @Sendable (SyncOutboundBatch) -> Bool) async throws -> InMemorySyncTransport.Hold {
        heldSend = nil
        a.log.onSend { batch in
            if isHeld(batch) { await self.holdTheSend(a, at: point) }
            return nil
        }
        try await take(a, line: line)
        try await until("it is sent", line: line) { heldSend != nil }
        let hold = try XCTUnwrap(heldSend, line: line)
        await hold.reached()
        return hold
    }

    private func holdTheSend(_ a: SyncServicesMac, at point: InMemorySyncTransport.Hold.Point) {
        if heldSend == nil { heldSend = a.hold(.send, at: point) }
    }

    func assertItEnds(_ a: SyncServicesMac, _ expected: SyncEnrollmentMemberState, _ message: String = "", line: UInt = #line) async throws {
        do {
            try await until("the enrollment has ended: \(message)", line: line) { a.enrollment.state == expected }
        } catch {
            return XCTFail("\(message): \(a.enrollment.state) is not \(expected)", line: line)
        }
        XCTAssertNil(try a.mac.vault.syncEnrollment(), message, line: line)
        XCTAssertNil(try a.mac.stored, message, line: line)
    }

    /// B is in the library: its Add is on the chain once, names a head that A has sent since, and B opens its envelope and
    /// follows the chain.
    func assertItIsAdded(_ a: SyncServicesMac, _ b: SyncServicesMac, _ result: SyncEnrollmentResult, offersRemoval: Bool = false,
                         _ message: String = "", line: UInt = #line) async throws {
        try await until("the Add is there: \(message)", line: line) { if case .added = a.enrollment.state { true } else { false } }
        let pass = try await a.sync.withCoordinator { await $0.pass }, path = try XCTUnwrap(pass, message, line: line).chain.path
        let adds = path.filter { if case .add(let member, _, _) = $0.body { member.card == b.mac.card } else { false } }
        let add = try XCTUnwrap(adds.first, message, line: line), admission = try a.mac.admission
        XCTAssertEqual(adds.count, 1, message, line: line)
        try await assertItEnds(a, .added(SyncAddedMac(name: "B", admission: add.digest, offersRemoval: offersRemoval)), message, line: line)
        XCTAssertEqual(try a.mac.vault.syncBinding()?.lateCancels, offersRemoval ? [add.digest.rawValue] : nil, message, line: line)
        guard case .add(let member, let tag, let counter) = add.body, let founder = path.first?.body, case .found(let own) = founder else {
            return XCTFail(message, line: line)
        }
        XCTAssertEqual(tag, result.enrollmentTag, message, line: line)
        XCTAssertEqual(member.displayName, "B", message, line: line)
        try await until("the head that the Add names is there: \(message)", line: line) {
            try a.mac.vault.syncOwnHead(of: admission, named: .head(own.headID)).head?.counter ?? 0 >= counter
        }
        // The run that added it starts a send cycle before it ends.
        try await until("the session may expire again: \(message)", line: line) { !SessionPolicy.isIdleExpiryHeld }

        let vault = b.mac.vault
        if try vault.syncBinding() == nil { _ = try vault.beginSyncBinding(libraryID: result.libraryID, userRecordName: Mac.account) }
        let joined = try await b.sync.withCoordinator { try await $0.join(transcript: result.transcript, addedBy: result.memberCard) }
        XCTAssertEqual(joined, .joined, message, line: line)
    }

    /// Neither the enrollment nor anything signed for it is left, and B is in no library.
    func assertItIsNotAdded(_ a: SyncServicesMac, _ result: SyncEnrollmentResult, _ message: String = "", line: UInt = #line) async throws {
        try await assertItEnds(a, .notAdded("B"), message, line: line)
        XCTAssertEqual(adds(in: result.libraryID), [], message, line: line)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, message, line: line)
    }

    /// The process ends, and with it the management session. The person opens the App again.
    func relaunch(_ services: SyncServicesMac) async throws {
        await services.quit()
        services.mac.vault.endManagementSession()
        try services.mac.vault.beginManagementSession(using: .accepted)
        await services.launch()
    }

    /// The Adds in CloudKit, whoever is on the chain.
    func adds(in library: SyncID) -> [String] {
        server.records(in: library).filter { $0.name.hasPrefix("s_") && $0.enrollmentTag != nil }.map(\.name)
    }
}

extension SyncEnrollmentMemberTestCase {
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
}
