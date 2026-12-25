import AskKeyDevicesTestSupport
import AskKeyTestSupport
import GRDB
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// B merges with A's library by the App's own flow (`SyncEnrollmentJoin.merge`), and both stay in sync from then on. A runs
/// as the App does, or the test does by hand what A sends. Synthetic values only.
@MainActor
class SyncMergeFlowTestCase: SyncJoinTestCase {
    /// The counter that an Add by hand names. What A had sent before is below it, also after a relaunch, which skips many.
    nonisolated static let headCounter: UInt64 = 1_000_000

    // MARK: Both Macs as the App runs them

    /// What A calls itself in its own flow.
    static let nameOfA = "Synthetic Mac"

    /// Both persons do their part, each through this Mac's own flow, from the link to B's confirmation. A takes that, and
    /// founds its library first if it has none.
    func enroll() async throws {
        await a.enrollment.start()
        try await pairWithAsFlow()
        try await confirm { try await self.a.enrollment.consent(allowRemote: true) }
        await a.enrollment.pairing?.tick()
    }

    /// A has added B and has these credentials, and B shows its plan.
    func beginPlanning(_ names: [String] = ["SYNTHETIC-A"], line: UInt = #line) async throws {
        try await beginWaiting()
        // Both Macs run in this process, where one session keeps the management session of both open.
        a.devices.syncPairing?.finish()
        for name in names { try a.mac.create(name) }
        try await add()
        try await pass(5 * 60, line: line)
        try assertItIsPlanned(line: line)
    }

    /// The person confirms the plan on screen, and B is a member.
    func merge(_ message: String = "", line: UInt = #line) async throws {
        try await join.merge(allowRemote: true)
        assertItHasJoined(message, line: line)
    }

    /// The Merge runs, and waits at that call of the scan that it makes.
    func beginMerge(holding point: InMemorySyncTransport.Hold.Point = .reply) async -> (merge: Task<Void, any Error>, hold: InMemorySyncTransport.Hold) {
        let hold = b.hold(.scanZone, at: point), merge = Task { try await self.join.merge(allowRemote: true) }
        await hold.reached()
        XCTAssertEqual(join.state?.step, .merging)
        return (merge, hold)
    }

    // MARK: A by hand

    /// B waits for its Add. A has these credentials, and from here on nothing of it reaches CloudKit by itself. `others` are
    /// members too, and always by hand.
    @discardableResult
    func beginByHand(_ names: [String] = ["SYNTHETIC-A"], others: [String] = []) async throws -> [Mac] {
        try await start()
        var macs: [Mac] = []
        for name in others { macs.append(try await member(name)) }
        try await pairAgain()
        try await confirm()
        try await takeOver()
        for name in names { try a.mac.create(name) }
        try await a.mac.sync()
        for mac in macs { try await mac.sync() }
        return macs
    }

    private func takeOver() async throws {
        await a.quit()
        a.mac.openGate()
        try await a.mac.relaunch()
        try await a.mac.coordinator.refresh()
    }

    /// A's Add of B. The head that it names is still to come.
    @discardableResult
    func addByHand() async throws -> SyncStatement { try await append(on: a.mac.coordinator, naming: Self.headCounter) }

    /// A's head that says what its library holds, or `versions`.
    func headOfA(_ counter: UInt64 = headCounter, listing versions: [SyncHead.Version]? = nil) async throws -> SyncFetchedRecord {
        try await a.mac.head(counter, listing: versions ?? a.mac.listed)
    }

    /// The other Mac's fetch, and what it has to send.
    func sync(_ macs: Mac...) async throws { for mac in macs { try await mac.sync() } }

    // MARK: What there is then

    /// B is a member, says so until the person has seen it, and nothing of the join is left.
    func assertItHasJoined(_ message: String = "", line: UInt = #line) {
        XCTAssertEqual(join.state, SyncJoinState(memberName: enrolled.memberName, step: .joined, obstacle: nil), message, line: line)
        assertItIsMember(message, line: line)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, message, line: line)
    }

    func assertItIsMember(_ message: String = "", line: UInt = #line) {
        let vault = b.mac.vault
        XCTAssertEqual(try vault.syncBinding()?.isMember, true, message, line: line)
        XCTAssertNil(try vault.syncEnrollment(), message, line: line)
        XCTAssertNil(try vault.syncMergeDigests(), message, line: line)
    }

    /// Lets both Macs fetch and send, each when it is due and A also by hand, until neither has news for the other.
    func syncBoth(line: UInt = #line) async throws {
        for _ in 0..<3 {
            for services in [a!, b!] {
                guard let schedule = services.sync.running?.schedule else {
                    try await services.mac.sync()
                    continue
                }
                let fetches = services.log.count(.fetch)
                try await until("\(services.mac.name) has synced", line: line) {
                    if services.log.count(.fetch) > fetches {
                        if await services.isIdle { return true }
                        // What is left may wait for a time of its own.
                        guard await schedule.cycle == nil, try !services.mac.isIdle else { return false }
                    }
                    let now = services.mac.clock.now()
                    if let next = await schedule.next, next > now { advance(by: next.timeIntervalSince(now)) }
                    return false
                }
            }
        }
    }

    /// Both Macs show these credentials, each once, and agree on what is still to be decided.
    func assertBothShow(_ credentials: [String], _ message: String = "", line: UInt = #line) async throws {
        try await syncBoth(line: line)
        for services in [a!, b!] {
            XCTAssertEqual(try services.mac.credentials, credentials.sorted(), "\(services.mac.name) \(message)", line: line)
        }
        XCTAssertEqual(try a.mac.shown, try b.mac.shown, message, line: line)
        XCTAssertEqual(try a.mac.undecided, try b.mac.undecided, message, line: line)
    }

    /// What B has of its own in these tests.
    static let own = ["SYNTHETIC-OWN = synthetic-value, ask", "SYNTHETIC-RECYCLED = synthetic-value, ask (deleted)"]
    static func shows(_ names: String...) -> [String] { own + names.map { "\($0) = synthetic-value, ask" } }
}

extension SyncTestMac {
    /// What its next head lists.
    var listed: [SyncHead.Version] { get throws { try vault.syncHeadLists(libraryID: Self.libraryID).versions } }

    var undecided: [String] {
        get throws {
            try vault.syncHolds().map { "hold \($0.itemID)" }.sorted() + vault.syncCollisions().map { "collision \($0.itemID)" }.sorted()
        }
    }

    /// Creates a credential here, also without a library.
    func keep(_ name: String, _ value: String = "synthetic-value", permission: CredentialPermission = .ask) throws {
        _ = try vault.createTextCredential(.init(name: name, value: value, permission: permission), using: .accepted)
    }
}

/// Calls `body` when a credential of one Mac changes for the first time, inside the transaction that does it.
final class SyncMergeHook: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?

    init(_ body: @escaping @Sendable () -> Void) { self.body = body }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { eventKind.tableName == "credentials" }
    func databaseDidChange(with event: DatabaseEvent) {
        let body = lock.withLock {
            defer { self.body = nil }
            return self.body
        }
        body?()
    }
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
}
