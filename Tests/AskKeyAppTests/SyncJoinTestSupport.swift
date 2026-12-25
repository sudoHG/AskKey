import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A has a library, and B joins it by the App's own flow (`SyncEnrollmentJoin`), over the simulated inbox and the in-memory
/// transport. What A's flow does is the test's: it shows the link, consents, and adds B. B has credentials of its own, which
/// a join leaves alone until its merge. Synthetic values only.
@MainActor
class SyncJoinTestCase: SyncEnrollmentTestCase {
    private(set) var a: SyncServicesMac!
    private(set) var b: SyncServicesMac!
    private(set) var enrollment: SyncTestEnrollment!
    /// What B stored with its confirmation.
    private(set) var enrolled: SyncEnrollment!
    /// What A verified.
    private(set) var verified: SyncEnrollmentResult?
    /// Everything in B's library before it joined.
    private var library: [String] = []

    static let hour: TimeInterval = 60 * 60
    static let day = 24 * hour

    var join: SyncEnrollmentJoin { b.join }
    var stored: SyncUnfinishedJoin? { get throws { try b.mac.vault.unfinishedSyncJoin() } }
    /// Every submission of B's confirmation, also one that did not get through.
    var submissions: [DeviceEnvelope] {
        let sender = b.mac.card.deviceID.text
        return inbox.sentEnvelopes.filter { $0.sender == sender && $0.kind == Int64(MessageKind.pairingConfirmation.rawValue) }
    }
    var scans: Int { b.log.count(.scan) }
    var requests: Int { b.log.count(.read) }

    // MARK: The steps of both Macs

    /// Two new Macs. A's library is in CloudKit unless A is still to found it, and B is in none.
    func start(isFounded: Bool = true) async throws {
        try await closeServices()
        try await startOver()
        (enrollment, enrolled, verified) = (nil, nil, nil)
        let a = try mac("A")
        try a.storeIdentity()
        if isFounded { try await a.found() }
        self.a = services(on: a)
        await self.a.launch()
        let b = try mac("B")
        try b.storeIdentity()
        for name in ["SYNTHETIC-OWN", "SYNTHETIC-RECYCLED"] {
            _ = try b.vault.createTextCredential(.init(name: name, value: "synthetic-value", groupName: "SYNTHETIC-GROUP"), using: .accepted)
        }
        try b.recycle("SYNTHETIC-RECYCLED")
        self.b = services(on: b)
        await self.b.launch()
        try await until("B has read that it is in no library") { self.b.state == .noLibrary }
        try keepLibrary()
    }

    /// A and B are members of one library, with a credential each.
    func startAsMembers() async throws {
        try await closeServices()
        try await startOver()
        (enrollment, enrolled, verified) = (nil, nil, nil)
        let macs = try await synced(["A", "B"])
        (a, b) = (try await launch(on: macs[0]), try await launch(on: macs[1]))
        try keepLibrary()
    }

    /// B's library as it is now is what a join leaves alone.
    func keepLibrary() throws { library = try ownRows() }

    /// A shows a link, and B begins with it.
    func beginPairing(isFounded: Bool = true) async throws {
        try await start(isFounded: isFounded)
        try await pairAgain()
    }

    /// The same between the two Macs that are there.
    func pairAgain(libraryID: SyncID = Mac.libraryID) async throws {
        a.devices.syncPairing?.finish()
        verified = nil
        enrollment = try await SyncTestEnrollment(a, b, libraryID: libraryID, isJoin: true) { self.verified = $0 }
    }

    /// The same with `member`, which is A if there is none, and `open` takes the link in B's window. That one also takes the
    /// member's code, and `hasConfirmed` follows it.
    func pair(with member: SyncServicesMac? = nil, opening open: (String) async throws -> Void) async throws {
        a.devices.syncPairing?.finish()
        verified = nil
        enrollment = try await SyncTestEnrollment(member ?? a, b, onConfirmation: { self.verified = $0 }, opening: open)
    }

    func hasConfirmed() async throws {
        enrolled = try XCTUnwrap(b.mac.vault.syncEnrollment())
        try await rest()
    }

    /// The same with the link that A's own flow shows.
    func pairWithAsFlow() async throws {
        enrollment = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing), isJoin: true)
    }

    /// Both codes are typed and B confirms, so its confirmation is stored. Returns once B waits. The first submissions fail
    /// with `errors`, and `consenting` is A's own flow, if it has begun the session.
    func confirm(failing errors: [DeviceTransportError] = [], rests: Bool = true, consenting: (() async throws -> Void)? = nil) async throws {
        try await join.enterCode(try await enrollment.consent(consenting).formatted)
        inbox.failNextSends(with: errors)
        try await join.confirm()
        enrolled = try XCTUnwrap(b.mac.vault.syncEnrollment())
        if rests { try await rest() }
    }

    /// B has confirmed, and waits for its Add.
    func beginWaiting(isFounded: Bool = true) async throws {
        try await beginPairing(isFounded: isFounded)
        try await confirm()
        XCTAssertEqual(try stored?.isWaiting, true)
    }

    /// B has cancelled, and no Add came.
    func beginCancelled(isFounded: Bool = true) async throws {
        try await beginWaiting(isFounded: isFounded)
        try await cancel()
        try await rest()
        try assertItIs(.cancelled)
    }

    /// A appends B's Add, and has sent the head that says what its library holds. `change` is for the draft of an Add that B
    /// may not take.
    @discardableResult
    func add(_ change: @escaping @Sendable (SyncChainDraft) -> SyncChainDraft = { $0 }) async throws -> SyncStatement {
        let add = try await a.sync.withCoordinator { try await self.append(on: $0, change) }
        try await until("A has sent its head") { await self.a.isIdle }
        return add
    }

    /// The Add alone, by A's `coordinator`. It names A's head with `counter`.
    func append(on coordinator: SyncCoordinator, naming counter: UInt64 = 1,
                _ change: @escaping @Sendable (SyncChainDraft) -> SyncChainDraft = { $0 }) async throws -> SyncStatement {
        let member = SyncStatement.Member(card: enrolled.joinerCard, headID: .random(), displayName: enrolled.joinerName)
        let (tag, transcript) = (enrolled.enrollmentTag, enrolled.transcript)
        return try await coordinator.append(approvedBy: try await a.mac.grant(.add(member, enrollmentTag: tag))) { pass in
            change(SyncChainDraft(body: .add(member, enrollmentTag: tag, enrollerHeadCounter: counter), epochKeys: pass.keyring.epochKeys,
                                  transcript: transcript))
        }
    }

    /// A appends B's Add, whose record, or that of the statement before it, only a newer version reads. Returns the good one.
    func addWhatNeedsAnUpdate(below: Bool, sealed: Bool) async throws -> SyncFetchedRecord {
        let before = below ? try await rotate() : nil, add = try await add()
        let good = try record((before ?? add).recordName)
        let key = try await a.sync.withCoordinator { await $0.pass?.keyring.membershipKey }
        insert(try newer(good, sealed: sealed, membershipKey: XCTUnwrap(key)))
        return good
    }

    /// A rotates, which changes the tip and nothing for B.
    @discardableResult
    func rotate() async throws -> SyncStatement { try await a.sync.withCoordinator { try await $0.append { Self.rotation($0) } } }

    nonisolated static func rotation(_ pass: SyncChainPass) -> SyncChainDraft {
        let epoch = pass.chain.state.newestEpoch + 1
        return SyncChainDraft(body: .rotate(leaves: [], newEpoch: epoch, departed: [], recoveryKey: .keep),
                              epochKeys: pass.keyring.epochKeys.merging([epoch: .init(size: .bits256)]) { $1 })
    }

    /// A and C, another member, each append to the same tip.
    func fork(with c: SyncTestMac) async throws {
        // So that what is held is A's statement, and not a head that it still sends.
        try await until("A has sent everything") { await self.a.isIdle }
        try await c.coordinator.refresh()
        server.ignoresChangeTags = true
        let hold = a.hold(.send, at: .request), first = Task { try await self.rotate() }
        await hold.reached()
        _ = try await c.rotate()
        await hold.release()
        _ = try await first.value
        server.ignoresChangeTags = false
    }

    /// Another member, which A has added before.
    func member(_ name: String) async throws -> SyncTestMac {
        let mac = try mac(name), member = mac.member, transcript = Mac.transcript(name)
        let tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
        let grant = try await a.mac.grant(.add(member, enrollmentTag: tag))
        _ = try await a.sync.withCoordinator {
            try await $0.append(approvedBy: grant) {
                SyncChainDraft(body: .add(member, enrollmentTag: tag, enrollerHeadCounter: 1), epochKeys: $0.keyring.epochKeys,
                               transcript: transcript)
            }
        }
        try await mac.join(addedBy: a.mac)
        return mac
    }

    /// Whether A's list has B, after a fetch.
    func isListed(_ add: SyncStatement) async throws -> Bool {
        try await a.sync.withCoordinator {
            try await $0.refresh()
            return await $0.pass?.chain.state.isMember(add.digest) == true
        }
    }

    // MARK: Time

    /// Returns once B's flow has done what is due, and waits for its next time or for nothing.
    func rest(line: UInt = #line) async throws {
        try await until("B's join waits", line: line) { self.join.isResting(on: self.b.mac.clock) }
    }

    /// Lets the time pass for both Macs, and B's flow take each step at its time.
    func pass(_ interval: TimeInterval, line: UInt = #line) async throws {
        let clock = b.mac.clock, end = clock.now().addingTimeInterval(interval)
        while let next = clock.nextWake, next <= end {
            advance(by: next.timeIntervalSince(clock.now()))
            try await rest(line: line)
        }
        advance(by: end.timeIntervalSince(clock.now()))
    }

    /// Lets the time pass at once, as while the Mac sleeps.
    func advance(by interval: TimeInterval) { for services in [a!, b!] { services.mac.clock.advance(by: interval) } }

    /// To the deadline or a time around it. Both Macs sleep until an hour before.
    func passToDeadline(_ offset: TimeInterval = 0, line: UInt = #line) async throws {
        let time = enrolled.deadline.addingTimeInterval(offset).timeIntervalSince(b.mac.clock.now())
        if time > Self.hour {
            advance(by: time - Self.hour)
            try await rest(line: line)
        }
        try await pass(min(time, Self.hour), line: line)
    }

    /// B's App ends, and is opened again. The management session is over.
    func relaunch(line: UInt = #line) async throws {
        await quit()
        await b.launch()
        try await rest(line: line)
    }

    func quit() async {
        await b.quit()
        b.mac.vault.endManagementSession()
    }

    /// The person opens the management window on B.
    func manage() throws { try b.mac.vault.beginManagementSession(using: .accepted) }

    /// The person cancels in the management window.
    func cancel() async throws {
        try manage()
        try await join.cancel()
    }

    // MARK: What is left

    /// Without SQLite's own table, which counts the rows that sync has ever had.
    private func rows() throws -> [String] { try b.mac.rows(without: ["sqlite_sequence"]) }
    private func ownRows() throws -> [String] { try rows().filter { !$0.hasPrefix("sync_") } }
    private func syncRows() throws -> [String] { try rows().filter { $0.hasPrefix("sync_") } }

    /// B waits for nothing any more, its library is what it was, and nothing of the other one is left, except that the
    /// binding says how it ended.
    func assertItEnded(_ end: SyncBindingPayload.State?, _ message: String = "", line: UInt = #line) async throws {
        let state: SyncServicesState = if let end { .ended(end) } else { .noLibrary }
        try await until("the state says so: \(message)", line: line) { self.b.state == state && self.join.state == nil }
        XCTAssertNil(try stored, message, line: line)
        XCTAssertNil(try b.mac.stored, message, line: line)
        XCTAssertEqual(try b.mac.vault.syncBinding()?.state, end, message, line: line)
        XCTAssertEqual(try ownRows(), library, message, line: line)
        let rows = try syncRows()
        XCTAssertEqual(rows.count, end == nil ? 0 : 1, "\(message): \(rows)", line: line)
        XCTAssertTrue(rows.allSatisfy { $0.hasPrefix("sync_state") }, message, line: line)
        XCTAssertNil(b.sync.running, message, line: line)
    }

    /// B still waits, for `step`, and names the member as that names itself.
    func assertItIs(_ step: SyncJoinState.Step, _ obstacle: SyncJoinObstacle? = nil, _ message: String = "", by memberName: String = "A",
                    line: UInt = #line) throws {
        XCTAssertEqual(join.state, SyncJoinState(memberName: memberName, step: step, obstacle: obstacle), message, line: line)
        XCTAssertNotNil(try stored, message, line: line)
        XCTAssertEqual(try ownRows(), library, message, line: line)
        let found = try b.mac.vault.syncBinding()?.isMember
        XCTAssertEqual(found, false, message, line: line)
    }

    /// B has read the library, and shows what a merge would do.
    func assertItIsPlanned(_ obstacle: SyncJoinObstacle? = nil, _ message: String = "", isChanged: Bool = false,
                           by memberName: String = "A", line: UInt = #line) throws {
        guard let plan = join.plan else {
            return XCTFail("\(message): \(String(describing: join.state)) is no plan", line: line)
        }
        XCTAssertEqual(try b.mac.vault.syncMergeDigests(), plan.digests, message, line: line)
        try assertItIs(.plan(plan, isChanged: isChanged), obstacle, message, by: memberName, line: line)
    }

    func assertItWaits(_ obstacle: SyncJoinObstacle? = nil, _ message: String = "", by memberName: String = "A", line: UInt = #line) throws {
        guard case .awaitingAdd(let waiting) = try stored?.enrollment.state else { return XCTFail("it does not wait: \(message)", line: line) }
        try assertItIs(.waiting(since: waiting.since), obstacle, message, by: memberName, line: line)
    }
}

extension SyncUnfinishedJoin {
    var isWaiting: Bool { if case .awaitingAdd = enrollment.state { true } else { false } }
    /// CloudKit has not said yet that it has the confirmation.
    var isUnsent: Bool { if case .awaitingAdd(let waiting) = enrollment.state { waiting.confirmation != nil } else { false } }
}

extension SyncEnrollmentJoin {
    /// The one on screen.
    var plan: SyncMergePlan? { if case .plan(let plan, _)? = state?.step { plan } else { nil } }
}

private extension SyncEnrollmentJoin {
    /// Nothing is due, and nothing runs.
    func isResting(on clock: ManualDeviceClock) -> Bool {
        steps == nil || !isAsked && timer != nil && clock.nextWake.map { $0 > clock.now() } == true
    }
}
